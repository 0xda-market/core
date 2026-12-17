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
        OFFER = { sku: SKU, amount: "11.99", currency: "USDT" }.freeze
        PRICE = BigDecimal(OFFER[:amount])

        def initialize(database:, marketplace:, catalog:, pricing:, instructions:, settlement:, clock:, network:, destination:)
          @settlement, @clock = settlement, clock
          @network, @destination = network.to_s.strip, destination.to_s.strip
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
              raise Core::Forbidden.new("buyer changed") unless current[:customer_user_id] == customer
              next OFFER.merge(status: "paid") if current[:paid]
              next OFFER.merge(status: "review") if current[:transfer_ref]
              next pending(current) if current[:payable] && ready?
              next OFFER.merge(status: "review") unless current[:lapsed] && @settlement
              next OFFER.merge(status: "review") unless @settlement.expire_unpaid(order_id: current[:order_id])

              @marketplace.release_quote(customer_user_id: customer, quote_id: current[:quote_id])
              @orders.where(order_id: current[:order_id]).update(closed_at: @clock.call)
            end
            product = @catalog.find_product(SKU)
            unless ready? && product.status == "active" && product.marketable? &&
                   @pricing.current_prices[SKU]&.amount_usdt == PRICE
              raise Core::Conflict.new("Ion unavailable", code: "product_unavailable")
            end
            next OFFER.merge(status: "available") unless buy

            quote = @marketplace.quote_ion(customer_user_id: customer)
            raise Core::Conflict.new("price changed", code: "price_changed") unless quote.total_price_usdt == PRICE

            result = @marketplace.accept(customer_user_id: customer, quote_id: quote.quote.id)
            @orders.insert(subject: subject, customer_user_id: customer, order_id: result.order.id,
                           network: @network, destination: @destination, instructions: @instructions)
            row = lookup(subject)
            raise Core::Conflict.new("payment unavailable", code: "payment_unavailable") unless row && row[:payable]

            pending(row)
          end
        end

        def receipt(subject)
          row = lookup(subject)
          OFFER.merge(status: "paid", order_id: row[:order_id], subject: subject) if row && row[:paid]
        end

        def handles?(order_id)
          !@orders.where(order_id: order_id).empty?
        end

        # The operator checks the actual transfer and memo. Only an exact
        # confirmation can reserve its reference and commit inventory.
        def confirm(order_id:, body:)
          result = @db.transaction(savepoint: true) do
            attempt = @orders.where(order_id: order_id).first
            raise Core::NotFound.new("ion_order", order_id) unless attempt
            @db.fetch("SELECT pg_advisory_xact_lock(hashtextextended(?, 0))", attempt[:subject]).all
            row = lookup(attempt[:subject])
            data = body.fetch("data", {})
            ref = body["reference"]
            unless @settlement && row && row[:order_id] == order_id && (row[:payable] || row[:paid] || row[:lapsed]) &&
                   ref.is_a?(String) && ref.match?(/\A[A-Za-z0-9:_-]{8,128}\z/) &&
                   body["received_usdt"].is_a?(String) && !body["received_usdt"].strip.empty? && data.is_a?(Hash) &&
                   data["memo"] == order_id && data["network"] == attempt[:network] &&
                   data["destination"] == attempt[:destination] && data["sender"].is_a?(String) &&
                   !data["sender"].strip.empty?
              raise Core::Conflict.new("verify the transfer and order manually", code: "ion_review_required")
            end
            if row[:transfer_ref] && row[:transfer_ref] != ref
              raise Core::Conflict.new("different transfer", code: "payment_reference_mismatch")
            end
            if row[:paid]
              next :review unless body["received_usdt"] == OFFER[:amount]
              next @marketplace.find_order(customer_user_id: attempt[:customer_user_id], order_id: order_id)
            end
            @orders.where(order_id: order_id).update(transfer_ref: ref)
            # Keep reported funds linked to this buyer even when the amount
            # or deadline prevents settlement. Commit the hold before raising.
            next :review unless row[:payable] && body["received_usdt"] == OFFER[:amount]

            proof = @settlement.confirm(order_id: order_id, reference: ref, received_usdt: OFFER[:amount], data: data)
            @marketplace.confirm_payment(order_id: order_id, reference: ref, settlement: proof)
          end
          raise Core::Conflict.new("verify the transfer and order manually", code: "ion_review_required") if result == :review

          result
        rescue Sequel::UniqueConstraintViolation
          raise Core::Conflict.new("transfer already used", code: "duplicate_transfer")
        end

        private

        def ready?
          @settlement && !@instructions.empty? && !@network.empty? && !@destination.empty?
        end

        def pending(row)
          OFFER.merge(status: "pending", order_id: row[:order_id], instructions: row[:instructions],
                      network: row[:network], destination: row[:destination],
                      ttl_seconds: [(row[:expires_at] - @clock.call).floor, 0].max,
                      expires_at: row[:expires_at].utc.iso8601)
        end

        def lookup(subject)
          @db.fetch(<<~SQL, PRICE, PRICE, PRICE, @clock.call, @clock.call, subject).first
            SELECT x.*, o.quote_id, s.expires_at,
              (s.state = 'settled' AND s.received_usdt = ? AND s.expected_usdt = ?
               AND s.currency = 'USDT' AND s.external_reference = x.transfer_ref
               AND o.payment->>'status' = 'confirmed' AND r.status = 'committed'
               AND o.status IN ('accepted','processing','pending','succeeded')
               AND o.payload #>> '{product,sku}' = '0x1_xping_ion' AND r.quantity = 1) AS paid,
              (s.state = 'pending' AND s.currency = 'USDT' AND s.expected_usdt = ?
               AND s.tolerance_bps = 0 AND s.expires_at > ? AND r.status = 'payment_pending'
               AND o.status = 'payment_pending') AS payable,
              (s.state = 'pending' AND s.expires_at <= ? AND s.external_reference IS NULL
               AND s.received_usdt IS NULL AND x.transfer_ref IS NULL
               AND r.status IN ('payment_pending', 'released')
               AND o.status IN ('payment_pending', 'cancelled')) AS lapsed
            FROM market.xping_ion_orders x
            JOIN market.orders o ON o.id = x.order_id
            JOIN market.listing_reservations r ON r.order_id = x.order_id AND r.customer_user_id = x.customer_user_id
            LEFT JOIN market.settlements s ON s.order_id = x.order_id
            WHERE x.subject = ? AND x.closed_at IS NULL
            ORDER BY (s.state = 'settled') DESC, s.created_at DESC LIMIT 1
          SQL
        end
      end
    end
  end
end
