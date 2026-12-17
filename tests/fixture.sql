-- Fixture covering the shapes that broke the upstream exporter:
-- partitioned table + children, composite FK, standalone unique index,
-- enum, array, view, quoted identifiers, comments.
CREATE SCHEMA demo;
COMMENT ON SCHEMA demo IS 'Demo shop schema.';

CREATE TYPE demo.order_status AS ENUM ('pending', 'paid', 'refunded');

CREATE TABLE demo.customers (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    email       text NOT NULL,
    "Full Name" text,
    country     char(2),
    created_at  timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE demo.customers IS 'One row per registered customer.';
COMMENT ON COLUMN demo.customers.email IS 'Login email; unique per customer.';
COMMENT ON COLUMN demo.customers."Full Name" IS 'Display name, free text.';

-- Standalone unique index, no constraint: upstream lost this.
CREATE UNIQUE INDEX customers_email_key ON demo.customers (email);

CREATE TABLE demo.orders (
    id          bigint NOT NULL,
    customer_id bigint NOT NULL REFERENCES demo.customers (id),
    total       numeric(12, 2) NOT NULL,
    status      demo.order_status NOT NULL DEFAULT 'pending',
    tags        text[],
    created_at  timestamptz NOT NULL,
    PRIMARY KEY (id, created_at)
) PARTITION BY RANGE (created_at);
COMMENT ON TABLE demo.orders IS 'Order header, partitioned monthly.';
COMMENT ON COLUMN demo.orders.total IS 'Order total in USD, before tax.';

CREATE TABLE demo.orders_2025 PARTITION OF demo.orders
    FOR VALUES FROM ('2025-01-01') TO ('2026-01-01');
CREATE TABLE demo.orders_2026 PARTITION OF demo.orders
    FOR VALUES FROM ('2026-01-01') TO ('2027-01-01');

CREATE TABLE demo.order_lines (
    order_id         bigint NOT NULL,
    order_created_at timestamptz NOT NULL,
    line_no          int NOT NULL,
    sku              text NOT NULL,
    qty              int NOT NULL CHECK (qty > 0),
    unit_price       numeric(12, 2) NOT NULL,
    PRIMARY KEY (order_id, order_created_at, line_no),
    FOREIGN KEY (order_id, order_created_at)
        REFERENCES demo.orders (id, created_at)
);
COMMENT ON TABLE demo.order_lines IS 'Order line items; composite FK to orders.';

CREATE VIEW demo.v_order_totals AS
    SELECT o.id, o.customer_id, sum(l.qty * l.unit_price) AS line_total
    FROM demo.orders o
    JOIN demo.order_lines l ON l.order_id = o.id
    GROUP BY o.id, o.customer_id;
COMMENT ON VIEW demo.v_order_totals IS 'Order totals recomputed from lines.';
