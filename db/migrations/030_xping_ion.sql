-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- Published separately after a Market listing and payment instructions exist.
WITH added AS (
  INSERT INTO market.products (sku, short_name, name, button_label, position, status, marketable, metadata)
  SELECT '0x1_xping_ion', 'xPing Ion', 'xPing Ion', 'xPing Ion',
         COALESCE(MAX(position), 0) + 1, 'inactive', true,
         '{"family":"0x1_xping_skin","skin":"ion","payment_modes":["USDT"],
           "purchase":{"quantity_mode":"single","fulfillment":"nilx_ion"}}'::jsonb
  FROM market.products
  ON CONFLICT (sku) DO NOTHING RETURNING sku
)
INSERT INTO market.product_prices (sku, amount_usdt, source)
SELECT sku, 11.99, 'core' FROM added;

-- The buyer is captured from a trusted handoff, never from a client-supplied address.
CREATE TABLE IF NOT EXISTS market.xping_ion_orders (
  subject text PRIMARY KEY CHECK (subject ~ '^[a-f0-9]{64}$'),
  customer_user_id uuid NOT NULL REFERENCES market.users(id),
  order_id text NOT NULL UNIQUE REFERENCES market.orders(id)
);
ALTER TABLE market.xping_ion_orders ENABLE ROW LEVEL SECURITY;
