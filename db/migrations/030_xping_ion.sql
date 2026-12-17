-- © 2026 aiaiaiai · aiaiaiai.org
-- SPDX-License-Identifier: MIT

-- Published separately after a Market listing and payment instructions exist.
  INSERT INTO market.products (sku, short_name, name, button_label, position, status, marketable, metadata)
  SELECT '0x1_xping_ion', 'xPing Ion', 'xPing Ion', 'xPing Ion',
         COALESCE(MAX(position), 0) + 1, 'inactive', true,
         '{"family":"0x1_xping_skin","skin":"ion","payment_modes":["USDT"],
           "purchase":{"quantity_mode":"single","fulfillment":"nilx_ion"}}'::jsonb
  FROM market.products
  ON CONFLICT (sku) DO NOTHING;

INSERT INTO market.product_prices (sku, amount_usdt, source)
SELECT sku, 11.99, 'core' FROM market.products p
WHERE sku = '0x1_xping_ion' AND metadata->>'family' = '0x1_xping_skin'
  AND NOT EXISTS (SELECT 1 FROM market.product_prices WHERE sku = p.sku);

-- The buyer is captured from a trusted handoff, never from a client-supplied address.
CREATE TABLE IF NOT EXISTS market.xping_ion_orders (
  created_at timestamptz NOT NULL DEFAULT now(),
  closed_at timestamptz,
  transfer_ref text UNIQUE,
  network text NOT NULL,
  destination text NOT NULL,
  instructions text NOT NULL,
  subject text NOT NULL CHECK (subject ~ '^[a-f0-9]{64}$'),
  customer_user_id uuid NOT NULL REFERENCES market.users(id),
  order_id text PRIMARY KEY REFERENCES market.orders(id)
);
CREATE UNIQUE INDEX IF NOT EXISTS ion_current_buyer ON market.xping_ion_orders(subject) WHERE closed_at IS NULL;
CREATE INDEX IF NOT EXISTS ion_attempts ON market.xping_ion_orders(customer_user_id, created_at);
ALTER TABLE market.xping_ion_orders ENABLE ROW LEVEL SECURITY;
