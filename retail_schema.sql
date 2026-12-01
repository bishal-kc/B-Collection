-- =============================================================================
-- Retail Clothing Store Management System — PostgreSQL schema (v14+)
-- =============================================================================
-- Design principles
--   1. Stock is never edited by hand. Every change goes through an append-only
--      ledger (inventory_movements). A trigger on the ledger updates the cached
--      product_variants.stock_qty, so the ledger and the cached number always agree.
--   2. Sales, returns, PO receipts and stock counts write to the ledger automatically:
--        * a sale line takes stock away while its sale is 'completed'
--        * voiding a sale puts the stock back
--        * a customer return puts stock back (unless the item is not resellable)
--        * receiving goods on a PO line (qty_received going up) adds stock
--        * a physical count (adjust_stock) posts the difference
--   3. Cost is frozen on each sale line (unit_cost) at the moment of sale, using
--      the weighted-average *landed* cost (supplier price + share of PO shipping).
--      Profit reports stay correct even after supplier prices change.
--   4. Purchases are inventory (an asset), not expenses. Cost reaches profit as
--      COGS when goods are sold, or as shrinkage when a count finds stock missing.
--      The expenses table holds operating costs only (rent, wages, utilities...).
--   5. Clothing is sold by size and colour, so a Product (style) has many
--      Variants (SKUs). Stock, price and reorder rules live on the variant.
--   6. Point-of-sale (POS) apps call record_sale / process_return / adjust_stock.
--      These run as one transaction each, so a half-written receipt can't exist.
--      The database also rejects a completed sale that has no lines.
-- =============================================================================

BEGIN;

CREATE SCHEMA IF NOT EXISTS retail;
SET search_path = retail, public;

-- -----------------------------------------------------------------------------
-- Enumerated types
-- -----------------------------------------------------------------------------
CREATE TYPE sale_status      AS ENUM ('open', 'completed', 'voided');
CREATE TYPE po_status        AS ENUM ('draft', 'ordered', 'partially_received', 'received', 'cancelled');
CREATE TYPE movement_reason  AS ENUM ('sale', 'sale_reversal', 'customer_return',
                                      'purchase_receipt', 'receipt_correction',
                                      'stock_count', 'adjustment', 'opening_balance');
CREATE TYPE payment_method   AS ENUM ('cash', 'card', 'bank_transfer', 'mobile', 'store_credit', 'other');

-- -----------------------------------------------------------------------------
-- Suppliers
-- -----------------------------------------------------------------------------
CREATE TABLE suppliers (
    supplier_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name             TEXT        NOT NULL UNIQUE,
    contact_name     TEXT,
    email            TEXT,
    phone            TEXT,
    address          TEXT,
    lead_time_days   SMALLINT    NOT NULL DEFAULT 14 CHECK (lead_time_days >= 0),
    payment_terms    TEXT,                       -- e.g. 'Net 30'
    is_active        BOOLEAN     NOT NULL DEFAULT TRUE,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- -----------------------------------------------------------------------------
-- Customers
-- -----------------------------------------------------------------------------
CREATE TABLE customers (
    customer_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    first_name       TEXT,
    last_name        TEXT,
    email            TEXT,
    phone            TEXT,
    marketing_opt_in BOOLEAN     NOT NULL DEFAULT FALSE,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    CHECK (email IS NOT NULL OR phone IS NOT NULL)
);
CREATE UNIQUE INDEX ux_customers_email ON customers (lower(email)) WHERE email IS NOT NULL;
CREATE UNIQUE INDEX ux_customers_phone ON customers (phone)        WHERE phone IS NOT NULL;

-- -----------------------------------------------------------------------------
-- Product catalogue: category -> product (style) -> variant (SKU)
-- -----------------------------------------------------------------------------
CREATE TABLE categories (
    category_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name             TEXT   NOT NULL,
    parent_id        BIGINT REFERENCES categories(category_id) ON DELETE RESTRICT,
    UNIQUE (parent_id, name)
);

CREATE TABLE products (
    product_id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    style_code            TEXT        NOT NULL UNIQUE,      -- e.g. 'TSH-CREW-001'
    name                  TEXT        NOT NULL,
    category_id           BIGINT      NOT NULL REFERENCES categories(category_id),
    brand                 TEXT,
    gender                TEXT        CHECK (gender IN ('men','women','unisex','kids')),
    season                TEXT,                              -- e.g. 'SS26', 'AW26'
    material              TEXT,
    preferred_supplier_id BIGINT      REFERENCES suppliers(supplier_id),
    is_active             BOOLEAN     NOT NULL DEFAULT TRUE,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE product_variants (
    variant_id       BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_id       BIGINT        NOT NULL REFERENCES products(product_id) ON DELETE RESTRICT,
    sku              TEXT          NOT NULL UNIQUE,
    barcode          TEXT          UNIQUE,
    size             TEXT          NOT NULL,                 -- 'S', 'M', '32x34', ...
    color            TEXT          NOT NULL,
    retail_price     NUMERIC(12,2) NOT NULL CHECK (retail_price >= 0),
    avg_unit_cost    NUMERIC(12,4) NOT NULL DEFAULT 0 CHECK (avg_unit_cost >= 0),  -- weighted-average landed cost, kept up to date by triggers
    stock_qty        INTEGER       NOT NULL DEFAULT 0 CHECK (stock_qty >= 0),      -- cache, kept up to date ONLY by the ledger trigger
    reorder_level    INTEGER       NOT NULL DEFAULT 5  CHECK (reorder_level >= 0), -- alert when stock_qty <= this
    reorder_qty      INTEGER       NOT NULL DEFAULT 20 CHECK (reorder_qty > 0),    -- default order quantity
    is_active        BOOLEAN       NOT NULL DEFAULT TRUE,
    UNIQUE (product_id, size, color)
);
CREATE INDEX ix_variants_product ON product_variants(product_id);

-- -----------------------------------------------------------------------------
-- Sales
-- -----------------------------------------------------------------------------
CREATE TABLE sales (
    sale_id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    receipt_no       TEXT           NOT NULL UNIQUE,
    sold_at          TIMESTAMPTZ    NOT NULL DEFAULT now(),
    status           sale_status    NOT NULL DEFAULT 'completed',
    customer_id      BIGINT         REFERENCES customers(customer_id),
    payment_method   payment_method NOT NULL,
    tax_amount       NUMERIC(12,2)  NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),  -- excluded from revenue
    cashier          TEXT           NOT NULL DEFAULT session_user,
    voided_at        TIMESTAMPTZ,
    void_reason      TEXT,
    CHECK ((status = 'voided') = (voided_at IS NOT NULL))
);
CREATE INDEX ix_sales_sold_at  ON sales(sold_at) WHERE status = 'completed';
CREATE INDEX ix_sales_customer ON sales(customer_id);

CREATE TABLE sale_items (
    sale_item_id     BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sale_id          BIGINT        NOT NULL REFERENCES sales(sale_id) ON DELETE CASCADE,
    variant_id       BIGINT        NOT NULL REFERENCES product_variants(variant_id),
    quantity         INTEGER       NOT NULL CHECK (quantity > 0),
    unit_price       NUMERIC(12,2) NOT NULL CHECK (unit_price >= 0),     -- defaults to the variant's retail_price
    discount_amount  NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (discount_amount >= 0),  -- line total discount
    unit_cost        NUMERIC(12,4) NOT NULL CHECK (unit_cost >= 0),      -- frozen avg cost at sale time
    line_revenue     NUMERIC(12,2) GENERATED ALWAYS AS (quantity * unit_price - discount_amount) STORED,
    line_cogs        NUMERIC(12,2) GENERATED ALWAYS AS (round(quantity * unit_cost, 2)) STORED,
    CHECK (discount_amount <= quantity * unit_price)
);
CREATE INDEX ix_sale_items_sale    ON sale_items(sale_id);
CREATE INDEX ix_sale_items_variant ON sale_items(variant_id);

-- -----------------------------------------------------------------------------
-- Customer returns (partial returns allowed; exchange = return + new sale)
-- -----------------------------------------------------------------------------
CREATE TABLE sale_returns (
    return_id        BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sale_id          BIGINT         NOT NULL REFERENCES sales(sale_id),
    returned_at      TIMESTAMPTZ    NOT NULL DEFAULT now(),
    refund_method    payment_method NOT NULL,
    reason           TEXT,                       -- 'wrong size', 'defective', ...
    processed_by     TEXT           NOT NULL DEFAULT session_user
);
CREATE INDEX ix_returns_sale ON sale_returns(sale_id);
CREATE INDEX ix_returns_time ON sale_returns(returned_at);

CREATE TABLE sale_return_items (
    return_item_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    return_id        BIGINT        NOT NULL REFERENCES sale_returns(return_id),
    sale_item_id     BIGINT        NOT NULL REFERENCES sale_items(sale_item_id),
    quantity         INTEGER       NOT NULL CHECK (quantity > 0),
    refund_amount    NUMERIC(12,2) NOT NULL CHECK (refund_amount >= 0),  -- defaults to the share of what was paid
    restock          BOOLEAN       NOT NULL DEFAULT TRUE  -- FALSE = damaged/unsellable: cost stays in COGS
);
CREATE INDEX ix_return_items_line ON sale_return_items(sale_item_id);

-- -----------------------------------------------------------------------------
-- Purchase orders
-- -----------------------------------------------------------------------------
CREATE TABLE purchase_orders (
    po_id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    po_number        TEXT        NOT NULL UNIQUE,
    supplier_id      BIGINT      NOT NULL REFERENCES suppliers(supplier_id),
    status           po_status   NOT NULL DEFAULT 'draft',
    order_date       DATE,
    expected_date    DATE,
    shipping_cost    NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (shipping_cost >= 0),  -- freight, duty: spread over items by value
    notes            TEXT,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    CHECK (expected_date IS NULL OR order_date IS NULL OR expected_date >= order_date)
);
CREATE INDEX ix_po_supplier ON purchase_orders(supplier_id);
CREATE INDEX ix_po_open ON purchase_orders(status) WHERE status IN ('ordered', 'partially_received');

CREATE TABLE purchase_order_items (
    po_item_id       BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    po_id            BIGINT        NOT NULL REFERENCES purchase_orders(po_id) ON DELETE CASCADE,
    variant_id       BIGINT        NOT NULL REFERENCES product_variants(variant_id),
    qty_ordered      INTEGER       NOT NULL CHECK (qty_ordered > 0),
    qty_received     INTEGER       NOT NULL DEFAULT 0,
    unit_cost        NUMERIC(12,4) NOT NULL CHECK (unit_cost >= 0),  -- supplier price, before shipping
    UNIQUE (po_id, variant_id),
    CHECK (qty_received BETWEEN 0 AND qty_ordered)
);
CREATE INDEX ix_po_items_variant ON purchase_order_items(variant_id);

-- -----------------------------------------------------------------------------
-- Inventory ledger (single source of truth for stock)
-- -----------------------------------------------------------------------------
CREATE TABLE inventory_movements (
    movement_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    variant_id       BIGINT          NOT NULL REFERENCES product_variants(variant_id),
    qty_change       INTEGER         NOT NULL CHECK (qty_change <> 0),   -- + in, - out
    unit_cost        NUMERIC(12,4)   NOT NULL,   -- cost per unit for this movement (defaults to current avg)
    reason           movement_reason NOT NULL,
    sale_item_id     BIGINT          REFERENCES sale_items(sale_item_id),
    return_item_id   BIGINT          REFERENCES sale_return_items(return_item_id),
    po_item_id       BIGINT          REFERENCES purchase_order_items(po_item_id),
    note             TEXT,
    created_by       TEXT            NOT NULL DEFAULT session_user,
    created_at       TIMESTAMPTZ     NOT NULL DEFAULT now()
);
CREATE INDEX ix_movements_variant_time ON inventory_movements(variant_id, created_at);
CREATE INDEX ix_movements_reason_time  ON inventory_movements(reason, created_at);

-- -----------------------------------------------------------------------------
-- Operating expenses
-- -----------------------------------------------------------------------------
CREATE TABLE expense_categories (
    expense_category_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name                TEXT NOT NULL UNIQUE          -- Rent, Payroll, Utilities, Marketing, ...
);

CREATE TABLE expenses (
    expense_id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    expense_date        DATE           NOT NULL DEFAULT current_date,
    expense_category_id BIGINT         NOT NULL REFERENCES expense_categories(expense_category_id),
    amount              NUMERIC(12,2)  NOT NULL CHECK (amount > 0),
    supplier_id         BIGINT         REFERENCES suppliers(supplier_id),   -- optional payee
    payment_method      payment_method NOT NULL DEFAULT 'bank_transfer',
    description         TEXT,
    reference_no        TEXT,                                               -- invoice / receipt number
    created_at          TIMESTAMPTZ    NOT NULL DEFAULT now()
);
CREATE INDEX ix_expenses_date ON expenses(expense_date);

-- =============================================================================
-- TRIGGERS: automatic stock adjustment and integrity rules
-- =============================================================================

-- Generic guard for append-only tables.
CREATE FUNCTION trg_append_only() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '% is append-only; post a correcting entry instead', TG_TABLE_NAME;
END $$;

-- 1. Ledger -> cached stock. The only code path that changes stock_qty.
--    The CHECK (stock_qty >= 0) blocks overselling: the whole transaction fails.
CREATE FUNCTION trg_apply_movement() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE product_variants
       SET stock_qty = stock_qty + NEW.qty_change
     WHERE variant_id = NEW.variant_id
    RETURNING COALESCE(NEW.unit_cost, avg_unit_cost) INTO NEW.unit_cost;
    RETURN NEW;
EXCEPTION WHEN check_violation THEN
    RAISE EXCEPTION 'Insufficient stock for SKU %: % in stock, % requested',
        (SELECT sku FROM product_variants WHERE variant_id = NEW.variant_id),
        (SELECT stock_qty FROM product_variants WHERE variant_id = NEW.variant_id),
        -NEW.qty_change
        USING ERRCODE = 'check_violation';
END $$;

CREATE TRIGGER inventory_movements_apply
BEFORE INSERT ON inventory_movements
FOR EACH ROW EXECUTE FUNCTION trg_apply_movement();

CREATE TRIGGER inventory_movements_append_only
BEFORE UPDATE OR DELETE ON inventory_movements
FOR EACH ROW EXECUTE FUNCTION trg_append_only();

-- 2. Sale lines: default price and cost.
CREATE FUNCTION trg_sale_item_defaults() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.unit_price IS NULL OR NEW.unit_cost IS NULL
       OR (TG_OP = 'UPDATE' AND NEW.variant_id <> OLD.variant_id) THEN
        SELECT COALESCE(NEW.unit_price, v.retail_price),
               CASE WHEN TG_OP = 'UPDATE' AND NEW.variant_id <> OLD.variant_id
                    THEN v.avg_unit_cost
                    ELSE COALESCE(NEW.unit_cost, v.avg_unit_cost) END
          INTO NEW.unit_price, NEW.unit_cost
          FROM product_variants v
         WHERE v.variant_id = NEW.variant_id;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER sale_items_defaults
BEFORE INSERT OR UPDATE OF variant_id, unit_price, unit_cost ON sale_items
FOR EACH ROW EXECUTE FUNCTION trg_sale_item_defaults();

-- A line counts against stock only while its sale is 'completed'.
-- Editing quantity/variant on a completed sale posts a reversal + a new deduction.
-- Once any of a line's units are returned, the line is locked.
CREATE FUNCTION trg_sale_item_stock() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    v_status sale_status;
BEGIN
    SELECT status INTO v_status FROM sales WHERE sale_id = NEW.sale_id;
    IF v_status = 'voided' THEN
        RAISE EXCEPTION 'Sale % is voided; its lines cannot change', NEW.sale_id;
    END IF;

    IF TG_OP = 'UPDATE' THEN
        IF EXISTS (SELECT 1 FROM sale_return_items WHERE sale_item_id = OLD.sale_item_id) THEN
            RAISE EXCEPTION 'Sale line % has returns and can no longer change', OLD.sale_item_id;
        END IF;
        IF NEW.variant_id = OLD.variant_id AND NEW.quantity = OLD.quantity THEN
            RETURN NEW;               -- price/discount edit: no stock effect
        END IF;
    END IF;

    IF v_status = 'completed' THEN
        IF TG_OP = 'UPDATE' THEN
            INSERT INTO inventory_movements (variant_id, qty_change, unit_cost, reason, sale_item_id, note)
            VALUES (OLD.variant_id, OLD.quantity, OLD.unit_cost, 'sale_reversal', OLD.sale_item_id, 'Line edited');
        END IF;
        INSERT INTO inventory_movements (variant_id, qty_change, unit_cost, reason, sale_item_id)
        VALUES (NEW.variant_id, -NEW.quantity, NEW.unit_cost, 'sale', NEW.sale_item_id);
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER sale_items_stock
AFTER INSERT OR UPDATE ON sale_items
FOR EACH ROW EXECUTE FUNCTION trg_sale_item_stock();

-- Lines of a completed or voided sale are permanent; void the sale instead.
CREATE FUNCTION trg_sale_item_no_delete() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM sales WHERE sale_id = OLD.sale_id AND status <> 'open') THEN
        RAISE EXCEPTION 'Lines of sale % cannot be deleted; void the sale instead', OLD.sale_id;
    END IF;
    RETURN OLD;
END $$;

CREATE TRIGGER sale_items_no_delete
BEFORE DELETE ON sale_items
FOR EACH ROW EXECUTE FUNCTION trg_sale_item_no_delete();

-- 3. Sale status changes: completing deducts stock, voiding restores it.
CREATE FUNCTION trg_sale_status_stock() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.status = 'voided' THEN
        RAISE EXCEPTION 'Sale % is voided and cannot be reopened', OLD.sale_id;
    END IF;
    IF EXISTS (SELECT 1 FROM sale_returns WHERE sale_id = OLD.sale_id) THEN
        RAISE EXCEPTION 'Sale % has returns; process a return for the remaining items instead of voiding', OLD.sale_id;
    END IF;

    IF OLD.status <> 'completed' AND NEW.status = 'completed' THEN
        INSERT INTO inventory_movements (variant_id, qty_change, unit_cost, reason, sale_item_id)
        SELECT variant_id, -quantity, unit_cost, 'sale', sale_item_id
          FROM sale_items WHERE sale_id = NEW.sale_id;

    ELSIF OLD.status = 'completed' AND NEW.status <> 'completed' THEN
        INSERT INTO inventory_movements (variant_id, qty_change, unit_cost, reason, sale_item_id, note)
        SELECT variant_id, quantity, unit_cost, 'sale_reversal', sale_item_id,
               'Sale ' || NEW.status || ': ' || COALESCE(NEW.void_reason, '')
          FROM sale_items WHERE sale_id = NEW.sale_id;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER sales_status_stock
AFTER UPDATE OF status ON sales
FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status)
EXECUTE FUNCTION trg_sale_status_stock();

-- Only 'open' (never-completed) sales may be deleted; others have stock history.
CREATE FUNCTION trg_sale_no_delete() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.status <> 'open' THEN
        RAISE EXCEPTION 'Sale % is %, so it cannot be deleted; void it instead', OLD.sale_id, OLD.status;
    END IF;
    RETURN OLD;
END $$;

CREATE TRIGGER sales_no_delete
BEFORE DELETE ON sales
FOR EACH ROW EXECUTE FUNCTION trg_sale_no_delete();

-- A completed sale must have at least one line. Checked at COMMIT, so the
-- header and its lines can be inserted in any order within one transaction.
CREATE FUNCTION trg_sale_has_lines() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM sale_items WHERE sale_id = NEW.sale_id)
       AND EXISTS (SELECT 1 FROM sales WHERE sale_id = NEW.sale_id AND status = 'completed') THEN
        RAISE EXCEPTION 'Completed sale % (receipt %) has no lines', NEW.sale_id, NEW.receipt_no;
    END IF;
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER sales_must_have_lines
AFTER INSERT OR UPDATE OF status ON sales
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW WHEN (NEW.status = 'completed')
EXECUTE FUNCTION trg_sale_has_lines();

-- 4. Customer returns.
CREATE FUNCTION trg_return_item_validate() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    v_line        sale_items%ROWTYPE;
    v_return_sale BIGINT;
    v_status      sale_status;
    v_prev_qty    INTEGER;
    v_prev_refund NUMERIC;
BEGIN
    SELECT sale_id INTO v_return_sale FROM sale_returns WHERE return_id = NEW.return_id;
    -- Lock the sale line so two simultaneous returns can't over-return it.
    SELECT * INTO v_line FROM sale_items WHERE sale_item_id = NEW.sale_item_id FOR UPDATE;

    IF v_line.sale_id IS DISTINCT FROM v_return_sale THEN
        RAISE EXCEPTION 'Sale line % does not belong to sale %', NEW.sale_item_id, v_return_sale;
    END IF;
    SELECT status INTO v_status FROM sales WHERE sale_id = v_line.sale_id;
    IF v_status <> 'completed' THEN
        RAISE EXCEPTION 'Only completed sales can be returned (sale % is %)', v_line.sale_id, v_status;
    END IF;

    SELECT COALESCE(SUM(quantity), 0), COALESCE(SUM(refund_amount), 0)
      INTO v_prev_qty, v_prev_refund
      FROM sale_return_items WHERE sale_item_id = NEW.sale_item_id;

    IF v_prev_qty + NEW.quantity > v_line.quantity THEN
        RAISE EXCEPTION 'Cannot return % unit(s) of sale line %: % sold, % already returned',
            NEW.quantity, NEW.sale_item_id, v_line.quantity, v_prev_qty;
    END IF;

    IF NEW.refund_amount IS NULL THEN
        -- Refund what the customer actually paid per unit (after discount).
        -- On the last unit, refund the exact remainder so rounding never drifts.
        NEW.refund_amount := CASE
            WHEN v_prev_qty + NEW.quantity = v_line.quantity THEN v_line.line_revenue - v_prev_refund
            ELSE round(v_line.line_revenue * NEW.quantity / v_line.quantity, 2) END;
    END IF;
    IF v_prev_refund + NEW.refund_amount > v_line.line_revenue THEN
        RAISE EXCEPTION 'Refunds on sale line % would exceed the % paid', NEW.sale_item_id, v_line.line_revenue;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER sale_return_items_validate
BEFORE INSERT ON sale_return_items
FOR EACH ROW EXECUTE FUNCTION trg_return_item_validate();

CREATE FUNCTION trg_return_item_restock() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.restock THEN
        INSERT INTO inventory_movements (variant_id, qty_change, unit_cost, reason, return_item_id)
        SELECT si.variant_id, NEW.quantity, si.unit_cost, 'customer_return', NEW.return_item_id
          FROM sale_items si WHERE si.sale_item_id = NEW.sale_item_id;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER sale_return_items_restock
AFTER INSERT ON sale_return_items
FOR EACH ROW EXECUTE FUNCTION trg_return_item_restock();

CREATE TRIGGER sale_returns_append_only
BEFORE UPDATE OR DELETE ON sale_returns
FOR EACH ROW EXECUTE FUNCTION trg_append_only();

CREATE TRIGGER sale_return_items_append_only
BEFORE UPDATE OR DELETE ON sale_return_items
FOR EACH ROW EXECUTE FUNCTION trg_append_only();

-- A return must have at least one line (checked at COMMIT).
CREATE FUNCTION trg_return_has_lines() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM sale_return_items WHERE return_id = NEW.return_id) THEN
        RAISE EXCEPTION 'Return % has no lines', NEW.return_id;
    END IF;
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER sale_returns_must_have_lines
AFTER INSERT ON sale_returns
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION trg_return_has_lines();

-- 5. PO receipts: stock goes up and the weighted-average landed cost is recalculated.
--    Placing an order does NOT change stock; it shows up as "on order" in the dashboard.
--    Landed unit cost = supplier price + PO shipping spread across lines by value.
CREATE FUNCTION trg_po_item_receive() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    v_delta     INTEGER := NEW.qty_received - CASE WHEN TG_OP = 'UPDATE' THEN OLD.qty_received ELSE 0 END;
    v_po_status po_status;
    v_shipping  NUMERIC;
    v_po_value  NUMERIC;
    v_landed    NUMERIC;
BEGIN
    SELECT status, shipping_cost INTO v_po_status, v_shipping
      FROM purchase_orders WHERE po_id = NEW.po_id;

    IF TG_OP = 'INSERT' AND v_po_status = 'received' THEN
        RAISE EXCEPTION 'PO % is fully received; create a new PO for extra items', NEW.po_id;
    END IF;
    IF v_delta = 0 THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.variant_id <> OLD.variant_id AND OLD.qty_received > 0 THEN
        RAISE EXCEPTION 'Cannot change the variant on a PO line that has receipts';
    END IF;
    IF v_po_status IN ('draft', 'cancelled') THEN
        RAISE EXCEPTION 'Cannot receive goods on PO % with status %', NEW.po_id, v_po_status;
    END IF;

    SELECT SUM(unit_cost * qty_ordered) INTO v_po_value
      FROM purchase_order_items WHERE po_id = NEW.po_id;
    v_landed := NEW.unit_cost
              + CASE WHEN v_po_value > 0 THEN v_shipping * NEW.unit_cost / v_po_value ELSE 0 END;

    IF v_delta > 0 THEN
        -- Weighted average: (on hand * old avg + received * landed cost) / (on hand + received)
        UPDATE product_variants
           SET avg_unit_cost = round((stock_qty * avg_unit_cost + v_delta * v_landed)
                                     / (stock_qty + v_delta), 4)
         WHERE variant_id = NEW.variant_id;
    END IF;

    INSERT INTO inventory_movements (variant_id, qty_change, unit_cost, reason, po_item_id)
    VALUES (NEW.variant_id, v_delta, round(v_landed, 4),
            CASE WHEN v_delta > 0 THEN 'purchase_receipt' ELSE 'receipt_correction' END::movement_reason,
            NEW.po_item_id);

    -- Keep the PO header status in step with its lines.
    UPDATE purchase_orders po
       SET status = CASE
                      WHEN agg.all_received THEN 'received'
                      WHEN agg.any_received THEN 'partially_received'
                      ELSE 'ordered'
                    END::po_status
      FROM (SELECT bool_and(qty_received = qty_ordered) AS all_received,
                   bool_or(qty_received > 0)            AS any_received
              FROM purchase_order_items WHERE po_id = NEW.po_id) agg
     WHERE po.po_id = NEW.po_id;

    RETURN NEW;
END $$;

CREATE TRIGGER po_items_receive
AFTER INSERT OR UPDATE OF qty_received ON purchase_order_items
FOR EACH ROW EXECUTE FUNCTION trg_po_item_receive();

-- A PO with received goods cannot be cancelled, reset, deleted, or have its
-- shipping cost changed (that cost is already baked into stock value).
CREATE FUNCTION trg_po_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM purchase_order_items WHERE po_id = OLD.po_id AND qty_received > 0)
       AND (TG_OP = 'DELETE'
            OR NEW.status IN ('cancelled', 'draft')
            OR NEW.shipping_cost <> OLD.shipping_cost) THEN
        RAISE EXCEPTION 'PO % has received goods; it cannot be cancelled, reset, deleted or re-costed', OLD.po_id;
    END IF;
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;

CREATE TRIGGER purchase_orders_guard
BEFORE UPDATE OF status, shipping_cost OR DELETE ON purchase_orders
FOR EACH ROW EXECUTE FUNCTION trg_po_guard();

-- =============================================================================
-- APPLICATION FUNCTIONS (the POS / back-office should call these)
-- SECURITY DEFINER lets cashiers record sales without write access to the tables.
-- =============================================================================

-- Record a complete sale in one call. p_lines example:
--   '[{"sku":"TSH-001-M-BLK","quantity":2},{"sku":"JNS-010-32-IND","quantity":1,"discount_amount":5}]'
-- Prices always come from the catalogue; markdowns are given as discount_amount.
CREATE FUNCTION record_sale(
    p_receipt_no     TEXT,
    p_payment_method payment_method,
    p_lines          JSONB,
    p_customer_id    BIGINT  DEFAULT NULL,
    p_tax_amount     NUMERIC DEFAULT 0
) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = retail, pg_temp AS $$
DECLARE
    v_sale_id BIGINT;
    v_bad_sku TEXT;
BEGIN
    IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) = 0 THEN
        RAISE EXCEPTION 'A sale needs at least one line';
    END IF;

    SELECT l->>'sku' INTO v_bad_sku
      FROM jsonb_array_elements(p_lines) l
     WHERE NOT EXISTS (SELECT 1 FROM product_variants v WHERE v.sku = l->>'sku' AND v.is_active)
     LIMIT 1;
    IF FOUND THEN
        RAISE EXCEPTION 'Unknown or inactive SKU: %', COALESCE(v_bad_sku, '(missing)');
    END IF;

    INSERT INTO sales (receipt_no, status, customer_id, payment_method, tax_amount, cashier)
    VALUES (p_receipt_no, 'open', p_customer_id, p_payment_method, p_tax_amount, session_user)
    RETURNING sale_id INTO v_sale_id;

    INSERT INTO sale_items (sale_id, variant_id, quantity, discount_amount)
    SELECT v_sale_id, v.variant_id, (l->>'quantity')::int, COALESCE((l->>'discount_amount')::numeric, 0)
      FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS t(l, n)
      JOIN product_variants v ON v.sku = l->>'sku'
     ORDER BY n;

    UPDATE sales SET status = 'completed' WHERE sale_id = v_sale_id;   -- deducts stock
    RETURN v_sale_id;
END $$;

-- Process a (partial) return. p_lines example:
--   '[{"sale_item_id":42,"quantity":1},{"sale_item_id":43,"quantity":1,"restock":false}]'
-- refund_amount per line is optional; it defaults to what the customer paid per unit.
CREATE FUNCTION process_return(
    p_sale_id       BIGINT,
    p_refund_method payment_method,
    p_lines         JSONB,
    p_reason        TEXT DEFAULT NULL
) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = retail, pg_temp AS $$
DECLARE
    v_return_id BIGINT;
BEGIN
    IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) = 0 THEN
        RAISE EXCEPTION 'A return needs at least one line';
    END IF;

    INSERT INTO sale_returns (sale_id, refund_method, reason, processed_by)
    VALUES (p_sale_id, p_refund_method, p_reason, session_user)
    RETURNING return_id INTO v_return_id;

    INSERT INTO sale_return_items (return_id, sale_item_id, quantity, refund_amount, restock)
    SELECT v_return_id,
           (l->>'sale_item_id')::bigint,
           (l->>'quantity')::int,
           (l->>'refund_amount')::numeric,
           COALESCE((l->>'restock')::boolean, TRUE)
      FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS t(l, n)
     ORDER BY n;

    RETURN v_return_id;
END $$;

-- Record a physical stock count; posts the difference to the ledger.
-- Returns the change applied (negative = shrinkage).
CREATE FUNCTION adjust_stock(p_sku TEXT, p_counted_qty INTEGER, p_note TEXT DEFAULT NULL)
RETURNS INTEGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = retail, pg_temp AS $$
DECLARE
    v_variant BIGINT;
    v_current INTEGER;
    v_delta   INTEGER;
BEGIN
    IF p_counted_qty IS NULL OR p_counted_qty < 0 THEN
        RAISE EXCEPTION 'Counted quantity must be zero or more';
    END IF;
    SELECT variant_id, stock_qty INTO v_variant, v_current
      FROM product_variants WHERE sku = p_sku FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown SKU: %', p_sku;
    END IF;

    v_delta := p_counted_qty - v_current;
    IF v_delta <> 0 THEN
        INSERT INTO inventory_movements (variant_id, qty_change, reason, note, created_by)
        VALUES (v_variant, v_delta, 'stock_count',
                COALESCE(p_note, 'Count: system ' || v_current || ', counted ' || p_counted_qty),
                session_user);
    END IF;
    RETURN v_delta;
END $$;

REVOKE ALL ON FUNCTION record_sale(TEXT, payment_method, JSONB, BIGINT, NUMERIC) FROM PUBLIC;
REVOKE ALL ON FUNCTION process_return(BIGINT, payment_method, JSONB, TEXT)      FROM PUBLIC;
REVOKE ALL ON FUNCTION adjust_stock(TEXT, INTEGER, TEXT)                        FROM PUBLIC;

-- =============================================================================
-- DASHBOARD VIEWS
-- =============================================================================

-- Sales velocity over the last 30 days, used for "days of cover".
CREATE VIEW v_sales_velocity_30d AS
SELECT si.variant_id,
       SUM(si.quantity)                  AS units_sold_30d,
       ROUND(SUM(si.quantity) / 30.0, 3) AS avg_daily_units
  FROM sale_items si
  JOIN sales s ON s.sale_id = si.sale_id
 WHERE s.status = 'completed'
   AND s.sold_at >= now() - interval '30 days'
 GROUP BY si.variant_id;

-- Quantity on open POs that has not arrived yet.
CREATE VIEW v_on_order AS
SELECT poi.variant_id,
       SUM(poi.qty_ordered - poi.qty_received) AS qty_on_order,
       MIN(po.expected_date)                   AS next_expected_date
  FROM purchase_order_items poi
  JOIN purchase_orders po ON po.po_id = poi.po_id
 WHERE po.status IN ('ordered', 'partially_received')
 GROUP BY poi.variant_id;

-- LOW STOCK ALERTS: active variants at or below their reorder level.
CREATE VIEW v_low_stock_alerts AS
SELECT v.variant_id,
       v.sku,
       p.style_code,
       p.name                                   AS product_name,
       v.size,
       v.color,
       v.stock_qty,
       v.reorder_level,
       COALESCE(oo.qty_on_order, 0)             AS qty_on_order,
       oo.next_expected_date,
       COALESCE(vel.avg_daily_units, 0)         AS avg_daily_units,
       CASE WHEN COALESCE(vel.avg_daily_units, 0) > 0
            THEN ROUND(v.stock_qty / vel.avg_daily_units, 1) END AS days_of_cover,
       CASE
         WHEN v.stock_qty = 0                            THEN 'OUT_OF_STOCK'
         WHEN v.stock_qty <= CEIL(v.reorder_level / 2.0) THEN 'CRITICAL'
         ELSE 'LOW'
       END                                      AS severity,
       -- TRUE when stock will run out before a new order could arrive.
       COALESCE(vel.avg_daily_units, 0) > 0
         AND v.stock_qty / vel.avg_daily_units < COALESCE(s.lead_time_days, 14) AS stockout_before_lead_time,
       -- TRUE when open POs already bring stock back above the reorder level.
       v.stock_qty + COALESCE(oo.qty_on_order, 0) > v.reorder_level            AS covered_by_open_po,
       -- Suggest ordering enough to get back above the reorder level, at least reorder_qty,
       -- minus what is already on its way.
       GREATEST(0,
                GREATEST(v.reorder_qty, v.reorder_level - v.stock_qty + 1)
                - COALESCE(oo.qty_on_order, 0)) AS suggested_order_qty,
       s.supplier_id,
       s.name                                   AS supplier_name,
       s.lead_time_days
  FROM product_variants v
  JOIN products p              ON p.product_id = v.product_id
  LEFT JOIN suppliers s        ON s.supplier_id = p.preferred_supplier_id
  LEFT JOIN v_on_order oo      ON oo.variant_id = v.variant_id
  LEFT JOIN v_sales_velocity_30d vel ON vel.variant_id = v.variant_id
 WHERE v.is_active AND p.is_active
   AND v.stock_qty <= v.reorder_level;

-- Every revenue/COGS event: sale lines (+) and return lines (-), dated when they happened.
-- A return that is not restocked takes back the revenue but leaves its cost in COGS
-- (the damaged item is a loss).
CREATE VIEW v_profit_lines AS
SELECT x.line_type,
       x.sale_id,
       x.sale_item_id,
       x.return_item_id,
       x.occurred_at,
       x.occurred_at::date          AS business_date,
       x.customer_id,
       x.variant_id,
       v.product_id,
       p.category_id,
       x.units,
       x.revenue,
       x.cogs,
       x.revenue - x.cogs           AS gross_profit
  FROM (
        SELECT 'sale'::text AS line_type, s.sale_id, si.sale_item_id, NULL::bigint AS return_item_id,
               s.sold_at AS occurred_at, s.customer_id, si.variant_id,
               si.quantity AS units, si.line_revenue AS revenue, si.line_cogs AS cogs
          FROM sale_items si
          JOIN sales s ON s.sale_id = si.sale_id
         WHERE s.status = 'completed'
        UNION ALL
        SELECT 'return', s.sale_id, si.sale_item_id, ri.return_item_id,
               r.returned_at, s.customer_id, si.variant_id,
               -ri.quantity, -ri.refund_amount,
               CASE WHEN ri.restock THEN -round(ri.quantity * si.unit_cost, 2) ELSE 0 END
          FROM sale_return_items ri
          JOIN sale_returns r ON r.return_id = ri.return_id
          JOIN sale_items si  ON si.sale_item_id = ri.sale_item_id
          JOIN sales s        ON s.sale_id = si.sale_id
       ) x
  JOIN product_variants v ON v.variant_id = x.variant_id
  JOIN products p         ON p.product_id = v.product_id;

-- Stock counts and manual adjustments, valued at cost. Negative value = shrinkage
-- (theft, damage, miscounts).
CREATE VIEW v_inventory_adjustments AS
SELECT m.movement_id,
       m.created_at,
       m.created_at::date                    AS business_date,
       m.variant_id,
       v.sku,
       m.reason,
       m.qty_change,
       m.unit_cost,
       round(m.qty_change * m.unit_cost, 2)  AS value_change,
       m.note,
       m.created_by
  FROM inventory_movements m
  JOIN product_variants v ON v.variant_id = m.variant_id
 WHERE m.reason IN ('stock_count', 'adjustment');

-- PROFIT MARGINS BY PRODUCT: planned margin (list price vs current cost)
-- and realised margin (what was actually earned, after discounts and returns).
CREATE VIEW v_product_margins AS
WITH sold AS (
    SELECT product_id,
           SUM(units)  FILTER (WHERE line_type = 'sale')   AS units_sold,
           -SUM(units) FILTER (WHERE line_type = 'return') AS units_returned,
           SUM(revenue)      AS net_revenue,
           SUM(cogs)         AS cogs,
           SUM(gross_profit) AS gross_profit
      FROM v_profit_lines
     GROUP BY product_id
), listed AS (
    SELECT product_id,
           AVG(retail_price)                       AS avg_retail_price,
           SUM(stock_qty * avg_unit_cost)          AS stock_value_at_cost,
           SUM(stock_qty)                          AS units_on_hand,
           -- variants never received (cost 0) are left out so they don't show a false 100%
           AVG(CASE WHEN retail_price > 0 AND avg_unit_cost > 0
                    THEN (retail_price - avg_unit_cost) / retail_price END) AS planned_margin
      FROM product_variants
     WHERE is_active
     GROUP BY product_id
)
SELECT p.product_id,
       p.style_code,
       p.name                                            AS product_name,
       c.name                                            AS category,
       p.season,
       p.brand,
       ROUND(l.avg_retail_price, 2)                      AS avg_retail_price,
       ROUND(l.planned_margin * 100, 1)                  AS planned_margin_pct,
       COALESCE(s.units_sold, 0)                         AS units_sold,
       COALESCE(s.units_returned, 0)                     AS units_returned,
       ROUND(100.0 * s.units_returned / NULLIF(s.units_sold, 0), 1) AS return_rate_pct,
       COALESCE(s.net_revenue, 0)                        AS net_revenue,
       COALESCE(s.cogs, 0)                               AS cogs,
       COALESCE(s.gross_profit, 0)                       AS gross_profit,
       ROUND(100 * s.gross_profit / NULLIF(s.net_revenue, 0), 1) AS realised_margin_pct,
       ROUND(l.planned_margin * 100 - 100 * s.gross_profit / NULLIF(s.net_revenue, 0), 1)
                                                         AS margin_leakage_pts,
       l.units_on_hand,
       ROUND(l.stock_value_at_cost, 2)                   AS stock_value_at_cost
  FROM products p
  JOIN categories c   ON c.category_id = p.category_id
  LEFT JOIN listed l  ON l.product_id = p.product_id
  LEFT JOIN sold s    ON s.product_id = p.product_id;

-- MONTHLY P&L:
--   net revenue (sales - refunds) - COGS = gross profit
--   gross profit - stock shrinkage - operating expenses = net profit
CREATE VIEW v_monthly_pnl AS
WITH rev AS (
    SELECT date_trunc('month', occurred_at)::date AS month,
           SUM(revenue) FILTER (WHERE line_type = 'sale')    AS gross_sales,
           -SUM(revenue) FILTER (WHERE line_type = 'return') AS refunds,
           SUM(revenue) AS net_revenue,
           SUM(cogs)    AS cogs
      FROM v_profit_lines GROUP BY 1
), shrink AS (
    SELECT date_trunc('month', created_at)::date AS month, -SUM(value_change) AS shrinkage
      FROM v_inventory_adjustments GROUP BY 1
), opex AS (
    SELECT date_trunc('month', expense_date)::date AS month, SUM(amount) AS operating_expenses
      FROM expenses GROUP BY 1
), months AS (
    SELECT month FROM rev UNION SELECT month FROM shrink UNION SELECT month FROM opex
), m AS (
    SELECT months.month,
           COALESCE(r.gross_sales, 0)        AS gross_sales,
           COALESCE(r.refunds, 0)            AS refunds,
           COALESCE(r.net_revenue, 0)        AS net_revenue,
           COALESCE(r.cogs, 0)               AS cogs,
           COALESCE(sh.shrinkage, 0)         AS stock_shrinkage,
           COALESCE(o.operating_expenses, 0) AS operating_expenses
      FROM months
      LEFT JOIN rev r     ON r.month  = months.month
      LEFT JOIN shrink sh ON sh.month = months.month
      LEFT JOIN opex o    ON o.month  = months.month
)
SELECT month,
       gross_sales,
       refunds,
       net_revenue,
       cogs,
       net_revenue - cogs                                                   AS gross_profit,
       ROUND(100 * (net_revenue - cogs) / NULLIF(net_revenue, 0), 1)        AS gross_margin_pct,
       stock_shrinkage,
       operating_expenses,
       net_revenue - cogs - stock_shrinkage - operating_expenses            AS net_profit,
       ROUND(100 * (net_revenue - cogs - stock_shrinkage - operating_expenses)
             / NULLIF(net_revenue, 0), 1)                                   AS net_margin_pct
  FROM m;

-- CUSTOMER VALUE: lifetime spend, visits and profit per customer.
CREATE VIEW v_customer_value AS
SELECT c.customer_id,
       c.first_name,
       c.last_name,
       c.email,
       COUNT(DISTINCT pl.sale_id) FILTER (WHERE pl.line_type = 'sale') AS visits,
       MIN(pl.occurred_at)        FILTER (WHERE pl.line_type = 'sale') AS first_purchase_at,
       MAX(pl.occurred_at)        FILTER (WHERE pl.line_type = 'sale') AS last_purchase_at,
       COALESCE(SUM(pl.revenue), 0)                                    AS net_revenue,
       COALESCE(SUM(pl.gross_profit), 0)                               AS gross_profit,
       ROUND(SUM(pl.revenue)
             / NULLIF(COUNT(DISTINCT pl.sale_id) FILTER (WHERE pl.line_type = 'sale'), 0), 2)
                                                                       AS avg_basket_value
  FROM customers c
  LEFT JOIN v_profit_lines pl ON pl.customer_id = c.customer_id
 GROUP BY c.customer_id, c.first_name, c.last_name, c.email;

-- HEADLINE KPIs: one row for the dashboard header tiles.
CREATE VIEW v_dashboard_kpis AS
WITH mtd AS (
    SELECT COALESCE(SUM(revenue), 0)                                 AS net_revenue,
           COALESCE(SUM(gross_profit), 0)                            AS gross_profit,
           COALESCE(-SUM(revenue) FILTER (WHERE line_type = 'return'), 0) AS refunds
      FROM v_profit_lines
     WHERE occurred_at >= date_trunc('month', now())
), exp AS (
    SELECT COALESCE(SUM(amount), 0) AS amount FROM expenses
     WHERE expense_date >= date_trunc('month', current_date)
), shr AS (
    SELECT COALESCE(-SUM(value_change), 0) AS amount FROM v_inventory_adjustments
     WHERE created_at >= date_trunc('month', now())
), alerts AS (
    SELECT COUNT(*)                                          AS low_stock_count,
           COUNT(*) FILTER (WHERE severity = 'OUT_OF_STOCK') AS out_of_stock_count,
           COUNT(*) FILTER (WHERE stockout_before_lead_time AND NOT covered_by_open_po)
                                                             AS urgent_reorder_count
      FROM v_low_stock_alerts
)
SELECT
    (SELECT COALESCE(SUM(revenue), 0) FROM v_profit_lines
      WHERE business_date = current_date)                                AS net_revenue_today,
    (SELECT COUNT(*) FROM sales
      WHERE status = 'completed' AND sold_at::date = current_date)       AS transactions_today,
    mtd.net_revenue                                                      AS net_revenue_mtd,
    mtd.refunds                                                          AS refunds_mtd,
    ROUND(100 * mtd.gross_profit / NULLIF(mtd.net_revenue, 0), 1)        AS gross_margin_pct_mtd,
    exp.amount                                                           AS expenses_mtd,
    shr.amount                                                           AS shrinkage_mtd,
    mtd.gross_profit - exp.amount - shr.amount                           AS net_profit_mtd,
    alerts.low_stock_count,
    alerts.out_of_stock_count,
    alerts.urgent_reorder_count,
    (SELECT COALESCE(ROUND(SUM(stock_qty * avg_unit_cost), 2), 0)
       FROM product_variants WHERE is_active)                            AS inventory_value_at_cost,
    (SELECT COUNT(*) FROM purchase_orders
      WHERE status IN ('ordered', 'partially_received')
        AND expected_date < current_date)                                AS overdue_po_count
  FROM mtd, exp, shr, alerts;

COMMIT;

-- =============================================================================
-- OPTIONAL: ACCESS ROLES (needs CREATEROLE). Create login users and add them
-- to a role, e.g.:  CREATE ROLE alice LOGIN PASSWORD '...' IN ROLE retail_cashier;
--   retail_cashier : sell, return, look up stock and customers. Cannot see costs or margins.
--   retail_manager : + catalogue, suppliers, POs, stock counts, voids, margin reports.
--   retail_owner   : + expenses and the full P&L / KPI dashboard.
-- Stock and average cost can't be written directly by any of these roles.
-- =============================================================================
BEGIN;
SET search_path = retail, public;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'retail_cashier') THEN CREATE ROLE retail_cashier NOLOGIN; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'retail_manager') THEN CREATE ROLE retail_manager NOLOGIN; END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'retail_owner')   THEN CREATE ROLE retail_owner   NOLOGIN; END IF;
END $$;

GRANT retail_cashier TO retail_manager;
GRANT retail_manager TO retail_owner;
GRANT USAGE ON SCHEMA retail TO retail_cashier;

-- Cashier
GRANT SELECT ON categories, products, sales, sale_returns, sale_return_items, v_low_stock_alerts TO retail_cashier;
GRANT SELECT, INSERT, UPDATE ON customers TO retail_cashier;
GRANT SELECT (variant_id, product_id, sku, barcode, size, color, retail_price, stock_qty, is_active)
      ON product_variants TO retail_cashier;
GRANT SELECT (sale_item_id, sale_id, variant_id, quantity, unit_price, discount_amount, line_revenue)
      ON sale_items TO retail_cashier;
GRANT EXECUTE ON FUNCTION record_sale(TEXT, payment_method, JSONB, BIGINT, NUMERIC),
                          process_return(BIGINT, payment_method, JSONB, TEXT) TO retail_cashier;

-- Manager
GRANT SELECT ON suppliers, product_variants, sale_items, purchase_orders, purchase_order_items,
                inventory_movements,
                v_sales_velocity_30d, v_on_order, v_profit_lines, v_inventory_adjustments,
                v_product_margins, v_customer_value TO retail_manager;
GRANT INSERT, UPDATE ON suppliers, categories, products, purchase_orders, purchase_order_items TO retail_manager;
GRANT DELETE ON purchase_orders, purchase_order_items TO retail_manager;          -- guarded by triggers
GRANT INSERT (product_id, sku, barcode, size, color, retail_price, reorder_level, reorder_qty, is_active),
      UPDATE (sku, barcode, size, color, retail_price, reorder_level, reorder_qty, is_active)
      ON product_variants TO retail_manager;
GRANT UPDATE (status, voided_at, void_reason) ON sales TO retail_manager;          -- voids
GRANT EXECUTE ON FUNCTION adjust_stock(TEXT, INTEGER, TEXT) TO retail_manager;

-- Owner
GRANT SELECT, INSERT, UPDATE, DELETE ON expenses, expense_categories TO retail_owner;
GRANT SELECT ON v_monthly_pnl, v_dashboard_kpis TO retail_owner;

COMMIT;
