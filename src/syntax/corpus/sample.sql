-- A small sales schema with a few queries.
-- Written for the syntax corpus; it is ordinary SQL.

/* Customers and the orders they place. */
CREATE TABLE customers (
    id          INTEGER PRIMARY KEY,
    name        VARCHAR(80) NOT NULL,
    email       VARCHAR(120) UNIQUE,
    country     CHAR(2),
    created_at  TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    active      BOOLEAN DEFAULT TRUE
);

CREATE TABLE orders (
    id          BIGINT PRIMARY KEY,
    customer_id INTEGER NOT NULL REFERENCES customers (id),
    status      VARCHAR(20) NOT NULL DEFAULT 'draft',
    total_cents INTEGER NOT NULL CHECK (total_cents >= 0),
    placed_at   TIMESTAMP,
    note        TEXT
);

CREATE INDEX idx_orders_customer ON orders (customer_id);

INSERT INTO customers (id, name, email, country, active)
VALUES
    (1, 'Ada Lovelace', 'ada@example.com', 'GB', TRUE),
    (2, 'Grace Hopper', 'grace@example.com', 'US', TRUE),
    (3, 'O''Brien', NULL, 'IE', FALSE);

INSERT INTO orders (id, customer_id, status, total_cents, placed_at, note)
VALUES (101, 1, 'shipped', 12999, '2024-03-01 10:15:00', 'leave at door'),
       (102, 1, 'placed', 4500, CURRENT_TIMESTAMP, NULL),
       (103, 2, 'cancelled', 0, NULL, 'customer asked');

-- Orders with a customer, only for active customers.
SELECT o.id,
       c.name,
       o.status,
       o.total_cents / 100.0 AS total,
       CASE
           WHEN o.total_cents >= 10000 THEN 'large'
           WHEN o.total_cents >= 1000 THEN 'medium'
           ELSE 'small'
       END AS bucket
FROM orders AS o
JOIN customers AS c ON c.id = o.customer_id
WHERE c.active = TRUE
  AND o.status <> 'cancelled'
ORDER BY o.total_cents DESC, c.name ASC
LIMIT 10;

/* One row per country: how many customers and what they spent. */
SELECT c.country,
       COUNT(*) AS customers,
       COUNT(o.id) AS orders,
       COALESCE(SUM(o.total_cents), 0) AS cents
FROM customers c
LEFT OUTER JOIN orders o ON o.customer_id = c.id
GROUP BY c.country
HAVING COUNT(*) > 0
ORDER BY cents DESC;

WITH recent AS (
    SELECT customer_id, SUM(total_cents) AS spent
    FROM orders
    WHERE placed_at >= '2024-01-01'
    GROUP BY customer_id
)
SELECT c.name, r.spent
FROM recent r
INNER JOIN customers c ON c.id = r.customer_id
WHERE r.spent > (SELECT AVG(total_cents) FROM orders);

UPDATE orders
SET status = 'shipped', note = 'tracked'
WHERE id = 102 AND status = 'placed';

DELETE FROM orders WHERE status = 'cancelled' AND total_cents = 0;

SELECT name AS "Customer name", '- special -' AS marker
FROM customers
WHERE name LIKE 'A%' OR name IS NULL;

BEGIN;
INSERT INTO orders (id, customer_id, status, total_cents) VALUES (104, 3, 'draft', 999);
COMMIT;
