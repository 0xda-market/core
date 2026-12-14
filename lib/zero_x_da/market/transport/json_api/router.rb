# frozen_string_literal: true

require "rack"
require_relative "response"

module ZeroXDA
  module Market
    module Transport
      class JSONAPI
        class Router
          include Response

          Route = Struct.new(:handler, :params, :public, :customer, keyword_init: true) do
            def public?
              public
            end

            def customer?
              customer
            end
          end

          def initialize(authentication:, error_mapper:, endpoint_handler:)
            @authentication = authentication
            @error_mapper = error_mapper
            @endpoint_handler = endpoint_handler
          end

          def call(environment)
            request = Rack::Request.new(environment)
            response = @error_mapper.call do
              route = resolve(request)

              if route.public? || (authorized?(request) && (!route.customer? || verified_customer?(request)))
                @endpoint_handler.public_send(route.handler, request, **route.params)
              else
                @error_mapper.unauthorized
              end
            end
            request.post? ? post_status_response(response) : response
          end

          private

          def authorized?(request)
            !@authentication || @authentication.authorized?(request)
          end

          # Rack environment keys cannot be supplied as HTTP request headers. A
          # trusted channel adapter sets this only *after* verifying provider
          # proof and resolving the authenticated market identity.
          def verified_customer?(request)
            id = request.get_header("zero_x_da.market.verified_customer_id")
            id.is_a?(String) && !id.strip.empty?
          end

          def resolve(request)
            method = request.request_method
            path = request.path_info

            return route(:health, public: true) if method == "GET" && path == "/health"
            if method == "GET" && path == "/v1/webapp/bootstrap" && available?(:products)
              return route(:webapp_bootstrap, public: true)
            end
            if method == "POST" && path == "/v1/auth/external" && available?(:authenticate_external)
              return route(:authenticate_external)
            end
            if method == "POST" && path == "/v1/auth/external/link" && available?(:authenticate_external)
              return route(:link_external)
            end
            if method == "GET" && path == "/v1/products" && available?(:products)
              return route(:products)
            end
            if method == "GET" && path == "/v1/currencies" && available?(:currencies)
              return route(:currencies)
            end
            if method == "GET" && path == "/v1/admin/prices/proposal" && available?(:price_proposal)
              return route(:price_proposal)
            end
            if method == "GET" && path == "/v1/admin/prices/history" && available?(:price_history)
              return route(:price_history)
            end
            if method == "POST" && path == "/v1/admin/prices" && available?(:apply_prices)
              return route(:apply_prices)
            end
            if method == "GET" && path == "/v1/admin/users/by-external-identity" &&
               available?(:users) && available?(:assign_admin)
              return route(:external_identity_user)
            end
            if method == "GET" && path == "/v1/users" && available?(:users)
              return route(:users)
            end
            if method == "POST" && path == "/v1/admin/users/set-admin" && available?(:assign_admin)
              return route(:assign_admin)
            end
            if method == "GET" && path == "/v1/broker/listings" && available?(:broker_listings)
              return route(:broker_listings)
            end
            if method == "POST" && path == "/v1/broker/listings" && available?(:broker_listings)
              return route(:create_broker_listing)
            end
            listing_match = path.match(%r{\A/v1/broker/listings/([^/]+)\z})
            if method == "PATCH" && listing_match && available?(:broker_listings)
              return route(:update_broker_listing, id: listing_match[1])
            end
            if method == "DELETE" && listing_match && available?(:broker_listings)
              return route(:withdraw_broker_listing, id: listing_match[1])
            end
            if method == "GET" && path == "/v1/denominations" && available?(:denominations)
              return route(:denominations)
            end
            if method == "GET" && (match = path.match(%r{\A/v1/denominations/([^/]+)/prices\z})) &&
               available?(:denominations)
              return route(:denomination_prices, code: match[1])
            end
            if method == "POST" && path == "/v1/admin/denomination-prices" && available?(:admin_denomination_prices)
              return route(:apply_denomination_prices)
            end
            if method == "GET" && path == "/v1/admin/denomination-prices/history" &&
               available?(:admin_denomination_prices)
              return route(:denomination_price_history)
            end
            if available?(:issuer_orders)
              return route(:create_issuer_order, customer: true) if method == "POST" && path == "/v1/issuer-orders"
              if method == "GET" && (match = path.match(%r{\A/v1/issuer-accounts/([^/]+)\z}))
                return route(:issuer_account_status, issuer: match[1], customer: true)
              end
              if (match = path.match(%r{\A/v1/issuer-orders/([^/]+)(/cancel)?\z}))
                return route(:find_issuer_order, id: match[1], customer: true) if method == "GET" && match[2].nil?
                return route(:cancel_issuer_order, id: match[1], customer: true) if method == "POST" && match[2]
              end
            end
            return route(:create_intent) if method == "POST" && path == "/v1/intents"

            if method == "GET" && (match = path.match(%r{\A/v1/intents/([^/]+)\z}))
              return route(:find_intent, id: match[1])
            end
            if method == "POST" && (match = path.match(%r{\A/v1/intents/([^/]+)/quotes\z}))
              return route(:quote_intent, id: match[1])
            end
            if method == "GET" && (match = path.match(%r{\A/v1/quotes/([^/]+)\z}))
              return route(:find_quote, id: match[1])
            end
            if method == "POST" && (match = path.match(%r{\A/v1/quotes/([^/]+)/accept\z}))
              return route(:accept_quote, id: match[1])
            end
            if method == "GET" && (match = path.match(%r{\A/v1/orders/([^/]+)\z}))
              return route(:find_order, id: match[1])
            end
            if method == "POST" && (match = path.match(%r{\A/v1/orders/([^/]+)/execute\z}))
              return route(:execute_order, id: match[1])
            end
            if method == "POST" && (match = path.match(%r{\A/v1/orders/([^/]+)/cancel\z}))
              return route(:cancel_order, id: match[1])
            end

            route(:not_found)
          end

          def available?(endpoint)
            @endpoint_handler.available?(endpoint)
          end

          def route(handler, public: false, customer: false, **params)
            Route.new(handler: handler, params: params, public: public, customer: customer)
          end
        end
      end
    end
  end
end
