# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT

require "bigdecimal"
require "sequel"

module ZeroXDA
  module Market
    module Marketplace
      class IonCheckout
        SKU = "0x1_xping_ion"
        PRICE = BigDecimal("11.99")
        OFFER = { sku: SKU, amount: "11.99", currency: "USDT" }.freeze

        def initialize(database:, marketplace:, catalog:, pricing:, instructions:)
          @db = database.connection
          @marketplace, @catalog, @pricing = marketplace, catalog, pricing
          @instructions = instructions.to_s.strip
          @orders = @db[Sequel.qualify(:market, :xping_ion_orders)]
        end

        # Serialize checkout retries on the same connection as the order,
        # inventory reservation and settlement. Preserve the original buyer.
        def checkout(context, buy:)
          subject = context.fetch("subject")
          customer = context.fetch("market_user_id")
          @db.transaction do
            @db.fetch("SELECT pg_advisory_xact_lock(hashtextextended(?, 0))", subject).all
            current = lookup(subject)
            if current
              raise Core::Forbidden.new("buyer changed", code: "buyer_changed") unless current[:customer_user_id] == customer
              next OFFER.merge(status: "paid") if current[:paid]
              next pending(current) if current[:payable] && !@instructions.empty?
              next OFFER.merge(status: "review") unless current[:retryable]
              @orders.where(subject: subject).delete if buy
            end
            product = @catalog.find_product(SKU)
            unless !@instructions.empty? && product.status == "active" && product.marketable? &&
                   @pricing.current_prices[SKU]&.amount_usdt == PRICE
              raise Core::Conflict.new("Ion unavailable", code: "product_unavailable")
            end
            next OFFER.merge(status: "available") unless buy

            quote = @marketplace.quote_ion(customer_user_id: customer)
            raise Core::Conflict.new("price changed", code: "price_changed") unless quote.total_price_usdt == PRICE

            result = @marketplace.accept(customer_user_id: customer, quote_id: quote.quote.id)
            @orders.insert(subject: subject, customer_user_id: customer, order_id: result.order.id)
            row = lookup(subject)
            raise Core::Conflict.new("payment unavailable", code: "payment_unavailable") unless row && row[:payable]

            pending(row)
          end
        end

        def receipt(subject)
          row = lookup(subject)
          OFFER.merge(status: "paid", order_id: row[:order_id], subject: subject) if row && row[:paid]
        end

        private

        def pending(row)
          OFFER.merge(status: "pending", order_id: row[:order_id], instructions: @instructions,
                      expires_at: row[:expires_at].utc.iso8601)
        end

        def lookup(subject)
          @db.fetch(<<~SQL, subject).first
            SELECT x.customer_user_id, x.order_id, s.expires_at,
              (s.state = 'settled' AND s.received_usdt = 11.99 AND s.expected_usdt = 11.99
               AND s.currency = 'USDT' AND length(trim(s.external_reference)) > 0
               AND o.payment->>'status' = 'confirmed' AND r.status = 'committed'
               AND o.status IN ('accepted','processing','pending','succeeded')
               AND o.payload #>> '{product,sku}' = '0x1_xping_ion' AND r.quantity = 1) AS paid,
              (s.state = 'pending' AND s.currency = 'USDT' AND s.expected_usdt = 11.99
               AND s.tolerance_bps = 0 AND s.expires_at > now() AND r.status = 'payment_pending'
               AND o.status = 'payment_pending') AS payable,
              (r.status = 'released' AND o.status = 'cancelled' AND
               (s.state IN ('expired','failed') OR s.id IS NULL)) AS retryable
            FROM market.xping_ion_orders x
            JOIN market.orders o ON o.id = x.order_id
            JOIN market.listing_reservations r ON r.order_id = x.order_id AND r.customer_user_id = x.customer_user_id
            LEFT JOIN market.settlements s ON s.order_id = x.order_id
            WHERE x.subject = ?
            ORDER BY (s.state = 'settled') DESC, s.created_at DESC LIMIT 1
          SQL
        end
      end
    end
  end
end
