# frozen_string_literal: true

require_relative "test_helper"
require "zero_x_da/market/adapters/postgres_database"
require "zero_x_da/market/adapters/postgres_migrator"
require "zero_x_da/market/adapters/postgres_store"
require "zero_x_da/market/adapters/postgres_manual_task_store"
require "zero_x_da/market/providers/manual_provider"
require "zero_x_da/market/identity/admin_service"
require "zero_x_da/market/identity/postgres_store"
require "zero_x_da/market/identity/service"
require "zero_x_da/market/identity/browser_session_store"
require "zero_x_da/market/catalog/postgres_store"
require "zero_x_da/market/catalog/service"
require "zero_x_da/market/listings/postgres_store"
require "zero_x_da/market/listings/service"

require "rack/mock"
require "zero_x_da/market/transport/manual_api"
require "zero_x_da/market/transport/manual_payment_confirmation"
require "zero_x_da/market/transport/nilx_browser_api"
require "zero_x_da/market/marketplace/ion_checkout"
require "zero_x_da/market/marketplace/service"
require "zero_x_da/market/pricing/postgres_store"
require "zero_x_da/market/pricing/service"
require "zero_x_da/market/settlement/manual_provider"
require "zero_x_da/market/settlement/postgres_store"
require "zero_x_da/market/settlement/integration"

class PostgresPersistenceTest < Minitest::Test
  DATABASE_URL = ENV["TEST_DATABASE_URL"]

  def setup
    skip "TEST_DATABASE_URL is not configured" unless DATABASE_URL

    @database = connect
    migrate(@database)
    @database.connection.run(<<~SQL)
      TRUNCATE market.user_identities,
               market.listing_reservations,
               market.broker_listings,
               market.telegram_updates,
               market.telegram_brokers,
               market.telegram_demo_orders,
               market.manual_tasks,
               market.orders,
               market.quotes,
               market.intents CASCADE
    SQL
    @database.connection.run("DELETE FROM market.users")
  end

  def teardown
    @database&.disconnect
  end

  def test_core_records_and_manual_tasks_survive_reconnection
    clock = MutableClock.new
    kernel, provider = build_application(@database, clock, SequenceIDs.new)

    intent = kernel.create_intent(
      capability: "manual.fulfillment",
      payload: { action: "deliver" },
      context: { customer: "customer-1" }
    )
    quote = kernel.quote_intent(intent.id)
    order = kernel.accept_quote(quote.id)
    pending = kernel.execute_order(order.id)
    task_id = pending.progress.fetch("reference")

    @database.disconnect
    @database = connect
    restarted_kernel, restarted_provider = build_application(
      @database,
      clock,
      -> { raise "a persisted lifecycle must not generate another id" }
    )

    assert_equal "pending", restarted_kernel.find_order(order.id).status
    assert_equal order.id, restarted_provider.fetch_task(task_id).order_id

    restarted_provider.complete_task(
      task_id,
      reference: "operator-result-1",
      data: { delivered: true }
    )
    completed = restarted_kernel.execute_order(order.id)

    assert_equal "succeeded", completed.status
    assert_equal "operator-result-1", completed.result.fetch("reference")
    assert completed.result.dig("data", "delivered")
    assert_equal 1, restarted_provider.fetch_task(task_id).version
    assert_equal provider.key, restarted_provider.key
  end

  def test_browser_handoff_survives_restart_and_can_only_be_consumed_once
    digest = SecureRandom.hex(32)
    now = Time.now.to_i
    store = ZeroXDA::Market::Identity::BrowserSessionStore.new(database: @database)
    store.put(digest, "handoff", { "point" => "золоті" }, now + 60)
    @database.disconnect
    @database = connect
    restarted = ZeroXDA::Market::Identity::BrowserSessionStore.new(database: @database)
    assert_nil restarted.consume(digest, "session", now)
    assert_equal({ "point" => "золоті" }, restarted.consume(digest, "handoff", now))
    assert_nil restarted.consume(digest, "handoff", now)
    restarted.put(digest, "session", { "seeds_authority" => "client_display" }, now + 60)
    assert_equal "client_display", restarted.read(digest, "session", now).fetch("seeds_authority")
    assert_nil restarted.read(digest, "session", now + 60)
  end

  def test_migrations_are_idempotent
    migrate(@database)

    versions = @database.connection[
      Sequel.qualify(:market, :schema_migrations)
    ].select_map(:version)
    assert_equal(
      %w[
        001_initial 002_telegram_demo 003_users_and_identities
        004_products 005_pricing 006_replace_premium_9m_with_12m
        007_product_catalog_localizations 008_legacy_catalog_rollback_window
        009_currencies_as_products 010_broker_listings
        011_marketplace_inventory 012_payment_aware_orders
        013_broker_order_decisions 014_automated_fx_rates
        015_localization_matrix 016_settlements 017_broker_earnings
        018_catalog_recipient_contract 019_broker_payout_guards
        020_0x1_subscription_catalog
        021_normalize_0x1_seeds_identifier
        022_issuer_denominations
        023_issuer_orders
        024_nilx_browser_sessions
        025_0x1_subscription_promotional_prices
        026_0x1_system_digital_supplier
        027_issuer_order_terms
        028_market_point_addresses
        029_subscription_market_broker
        030_xping_ion
      ],
      versions
    )
  end

  def test_product_catalog_is_seeded_and_survives_reconnection
    store = ZeroXDA::Market::Catalog::PostgresStore.new(database: @database)

    assert_equal 6, store.list_products(status: "active").length
    premium = store.find_product("premium_9m")
    assert_equal "Telegram Premium 9 months", premium.name
    assert_equal "Premium 9m", premium.short_name
    assert_equal "en_US", premium.locale
    assert_equal 9, premium.metadata.fetch("duration_months")
    assert_equal "single", premium.metadata.dig("purchase", "quantity_mode")
    assert_equal %w[self username], premium.metadata.dig("purchase", "recipient", "modes")

    ukrainian = store.find_product("premium_9m", locale: "uk_UA")
    assert_equal "Telegram Premium 9 міс.", ukrainian.name
    assert_equal "Premium 9 міс.", ukrainian.button_label
    assert_equal "uk_UA", ukrainian.locale

    russian_kazakhstan = store.find_product("premium_9m", locale: "ru_KZ")
    assert_equal "Telegram Premium на 9 месяцев", russian_kazakhstan.name
    assert_equal "Premium 9 мес.", russian_kazakhstan.button_label
    assert_equal "ru_RU", russian_kazakhstan.locale

    german = store.find_product("premium_9m", locale: "de_DE")
    assert_equal "Telegram Premium 9 months", german.name
    assert_equal "en_US", german.locale

    refute store.find_product("premium_12m").marketable?

    @database.disconnect
    @database = connect
    restarted = ZeroXDA::Market::Catalog::PostgresStore.new(database: @database)

    assert_equal %w[
      premium_3m premium_6m premium_9m
      stars_500 stars_1000 stars_3000
    ], restarted.list_products(status: "active").map(&:sku)
  end

  def test_currency_products_are_seeded_as_non_marketable
    store = ZeroXDA::Market::Catalog::PostgresStore.new(database: @database)

    currencies = store.list_products(status: "active", marketable: false)
    assert_equal %w[usdt usd uah rub eur gbp chf pln czk huf], currencies.map(&:sku)
    refute currencies.any?(&:marketable?)
    assert currencies.all?(&:currency?)

    usdt = currencies.find { |currency| currency.sku == "usdt" }
    assert_equal BigDecimal("1"), usdt.current_price_usdt

    eur = currencies.find { |currency| currency.sku == "eur" }
    assert_equal %w[de_DE fr_FR it_IT es_ES], eur.metadata.fetch("locales")
    rub = currencies.find { |currency| currency.sku == "rub" }
    assert_equal %w[ru_RU], rub.metadata.fetch("locales")

    assert_equal 16, store.list_products(status: "active", marketable: nil).length
  end

  def test_product_price_snapshot_tracks_internal_editor_and_history
    user_id = "00000000-0000-4000-8000-000000000071"
    @database.connection[Sequel.qualify(:market, :users)].insert(
      id: user_id,
      role: "admin",
      status: "active"
    )
    price_id = @database.connection[
      Sequel.qualify(:market, :product_prices)
    ].insert(
      sku: "premium_3m",
      amount_usdt: 12.5,
      source: "admin",
      set_by_user_id: user_id,
      created_at: Time.utc(2026, 7, 19, 12, 0, 0)
    )

    product = @database.connection[
      Sequel.qualify(:market, :products)
    ].where(sku: "premium_3m").first
    assert_equal price_id, product.fetch(:current_price_id)
    assert_equal BigDecimal("12.5"), BigDecimal(product.fetch(:current_price_usdt).to_s)
    assert_equal user_id, product.fetch(:price_updated_by_user_id).to_s
    assert_equal user_id, product.fetch(:updated_by_user_id).to_s
  ensure
    if @database
      @database.connection[Sequel.qualify(:market, :product_prices)]
               .where(sku: "premium_3m")
               .delete
      @database.connection[Sequel.qualify(:market, :products)]
               .where(sku: "premium_3m")
               .update(
                 current_price_id: nil,
                 current_price_usdt: nil,
                 price_updated_at: nil,
                 price_updated_by_user_id: nil,
                 updated_by_user_id: nil
               )
    end
  end

  def test_external_identity_survives_reconnection
    clock = MutableClock.new
    identifiers = [
      "00000000-0000-4000-8000-000000000001",
      "00000000-0000-4000-8000-000000000002"
    ].each
    service = build_identity_service(@database, clock, -> { identifiers.next })
    first = service.authenticate(
      provider: "telegram",
      provider_user_id: 77,
      provider_data: { chat_id: "77", username: "zero" }
    )

    @database.disconnect
    @database = connect
    restarted = build_identity_service(
      @database,
      clock,
      -> { raise "an existing identity must not generate another id" }
    )
    second = restarted.authenticate(
      provider: "telegram",
      provider_user_id: 77,
      provider_data: { chat_id: "770", username: "zero_updated" }
    )

    refute second.created
    assert_equal first.user.id, second.user.id
    assert_equal first.identity.id, second.identity.id
    assert_equal "770", second.identity.provider_data.fetch("chat_id")
  end

  def test_ion_uses_one_order_and_requires_both_settlement_and_committed_inventory
    @database.connection.transaction(rollback: :always) do
      @database.connection.run("UPDATE market.products SET status = 'active' WHERE sku = '0x1_xping_ion'")
      now = Time.now.utc.round(6)
      clock = -> { now }
      market = ZeroXDA::Market
      users = market::Identity::PostgresStore.new(database: @database)
      identity = market::Identity::Service.new(store: users, clock: clock)
      subject = "a" * 64
      customer = identity.authenticate(provider: "nilx", provider_user_id: subject).user
      broker = identity.authenticate(provider: "telegram", provider_user_id: 77, role: "broker").user
      catalog = market::Catalog::Service.new(store: market::Catalog::PostgresStore.new(database: @database))
      pricing = market::Pricing::Service.new(store: market::Pricing::PostgresStore.new(database: @database),
                                             catalog: catalog, clock: clock)
      listings = market::Listings::Service.new(store: market::Listings::PostgresStore.new(database: @database),
                                               users: users, catalog: catalog, clock: clock)
      listings.create(actor_user_id: broker.id, sku: "0x1_xping_ion", quantity: "2", price_amount: "1", currency: "USDT")
      settlement = market::Settlement::ManualProvider.new(clock: clock,
        store: market::Settlement::PostgresStore.new(database: @database))
      provider = market::Providers::ManualProvider.new(key: "manual.default", clock: clock, quote_ttl: 600)
      kernel = market::Core::Kernel.new(providers: { "manual.fulfillment" => provider }, settlement: settlement,
        store: market::Adapters::PostgresStore.new(database: @database), clock: clock, id_generator: SecureRandom.method(:uuid))
      service = market::Marketplace::Service.new(kernel: kernel, catalog: catalog, pricing: pricing, listings: listings,
        settlement_provider: settlement)
      ion = market::Marketplace::IonCheckout.new(database: @database, marketplace: service, catalog: catalog,
                                                 pricing: pricing, instructions: "test only", clock: clock,
                                                 settlement: settlement, network: "test", destination: "vault")
      buyer = { "subject" => subject, "market_user_id" => customer.id }
      assert_raises(ZeroXDA::Market::Core::Forbidden) { service.quote(customer_user_id: customer.id, sku: "0x1_xping_ion") }
      assert_equal "available", ion.checkout(buyer, buy: false)[:status]
      order = ion.checkout(buyer, buy: true)
      assert_equal "pending", order[:status]
      assert_equal order, ion.checkout(buyer, buy: true)
      assert_nil ion.receipt(subject)
      first = order[:order_id]
      now += 601
      assert_equal "available", ion.checkout(buyer, buy: false)[:status]
      assert_equal "expired", settlement.find_by_order(first).state
      assert_equal "released", listings.reservation_for_order(first).status
      assert_equal "cancelled", kernel.find_order(first).status
      browser = Rack::MockRequest.new(market::Transport::NilxBrowserAPI.new(
        store: market::Identity::BrowserSessionStore.new(database: @database), identity_service: identity,
        token: "h" * 32, ion: ion, clock: -> { now.to_i }
      ))
      auth = { "HTTP_AUTHORIZATION" => "Bearer #{"h" * 32}", "CONTENT_TYPE" => "application/json" }
      visit = { subject: subject, point: "kyiv", seeds: "0", avaia: { latitude: 50, longitude: 30 },
                recipient: "0x1sky", visit_id: "v" * 43, return_path: "/" }
      handoff = browser.post("/handoffs", auth.merge(input: JSON.generate(visit)))
      assert_equal 201, handoff.status
      exchange = browser.post("/exchange", "HTTP_ORIGIN" => "https://nilx.one",
        "CONTENT_TYPE" => "application/x-www-form-urlencoded", input: "code=#{JSON.parse(handoff.body).fetch('code')}")
      assert_equal 303, exchange.status
      headers = { "HTTP_COOKIE" => exchange["set-cookie"].split(";").first,
                  "HTTP_ORIGIN" => "https://0xda-market.nilx.one", "HTTP_X_MARKET_CSRF" => "1",
                  "CONTENT_TYPE" => "application/json" }
      placed = browser.post("/ion", headers.merge(input: JSON.generate(market::Marketplace::IonCheckout::OFFER)))
      assert_equal 200, placed.status
      order = JSON.parse(placed.body, symbolize_names: true)
      assert_equal "pending", order[:status]
      refute order.key?(:subject)
      assert_equal "vault", order[:destination]
      assert_equal "test", order[:network]
      refute_equal first, order[:order_id]
      assert ion.handles?(first)
      evidence = { "reference" => "test-ion", "received_usdt" => "11.99",
                   "data" => { "network" => "test", "destination" => "vault",
                               "sender" => "buyer", "memo" => order[:order_id] } }
      assert_raises(market::Core::Conflict) { ion.confirm(order_id: first, body: evidence) }
      assert_raises(market::Core::Conflict) { ion.confirm(order_id: order[:order_id], body: evidence.except("received_usdt")) }
      assert_raises(market::Core::Conflict) { ion.confirm(order_id: order[:order_id], body: evidence.merge("data" => {})) }
      assert_nil ion.receipt(subject)
      operator = Rack::MockRequest.new(market::Transport::ManualAPI.new(
        provider: provider, token: "o" * 32, marketplace: service, settlement_provider: settlement, ion_checkout: ion
      ))
      confirmation = "/v1/market/orders/#{order[:order_id]}/payment/confirm"
      lookup = auth.merge(input: JSON.generate(subject: subject))
      assert_equal 404, browser.post("/ion/receipt", lookup).status
      assert_equal 401, operator.post(confirmation, auth.merge(input: JSON.generate(evidence))).status
      operator_headers = auth.merge("HTTP_AUTHORIZATION" => "Bearer #{"o" * 32}", input: JSON.generate(evidence))
      2.times { assert_equal 200, operator.post(confirmation, operator_headers).status }
      receipt = browser.post("/ion/receipt", lookup)
      assert_equal 200, receipt.status
      assert_equal({ "subject" => subject, "order_id" => order[:order_id], "sku" => "0x1_xping_ion",
                     "amount" => "11.99", "currency" => "USDT", "status" => "paid" }, JSON.parse(receipt.body))
      assert_nil ion.receipt("b" * 64)
      assert_equal order[:order_id], ion.receipt(subject)[:order_id]
      assert_equal "paid", ion.checkout(buyer, buy: true)[:status]
      other = identity.authenticate(provider: "nilx", provider_user_id: "b" * 64).user
      second = ion.checkout({ "subject" => "b" * 64, "market_user_id" => other.id }, buy: true)
      evidence["data"]["memo"] = second[:order_id]
      assert_raises(market::Core::Conflict) { ion.confirm(order_id: second[:order_id], body: evidence) }
      assert_nil ion.receipt("b" * 64)

      mismatch = evidence.merge("reference" => "short-payment", "received_usdt" => "11.98")
      assert_raises(market::Core::Conflict) { ion.confirm(order_id: second[:order_id], body: mismatch) }
      other_buyer = { "subject" => "b" * 64, "market_user_id" => other.id }
      assert_equal "review", ion.checkout(other_buyer, buy: false)[:status]
      now += 601
      assert_equal "review", ion.checkout(other_buyer, buy: true)[:status]
      assert_nil ion.receipt("b" * 64)
    end
  end

  def test_broker_listings_survive_reconnection
    clock = MutableClock.new
    identifiers = [
      "00000000-0000-4000-8000-000000000031",
      "00000000-0000-4000-8000-000000000032",
      "00000000-0000-4000-8000-000000000033"
    ].each
    users = ZeroXDA::Market::Identity::PostgresStore.new(database: @database)
    identity = ZeroXDA::Market::Identity::Service.new(
      store: users,
      clock: clock,
      id_generator: -> { identifiers.next }
    )
    broker = identity.authenticate(provider: "telegram", provider_user_id: 77, role: "broker").user
    catalog = ZeroXDA::Market::Catalog::Service.new(
      store: ZeroXDA::Market::Catalog::PostgresStore.new(database: @database)
    )
    service = ZeroXDA::Market::Listings::Service.new(
      store: ZeroXDA::Market::Listings::PostgresStore.new(database: @database),
      users: users,
      catalog: catalog,
      clock: clock,
      id_generator: -> { identifiers.next }
    )
    listing = service.create(
      actor_user_id: broker.id,
      sku: "stars_500",
      quantity: "2",
      price_amount: "10.12345678",
      currency: "USDT"
    )
    assert_equal ["stars_500"], service.executable_skus(
      client_unit_prices_usdt: { "stars_500" => BigDecimal("12") },
      quantity: "1"
    )

    @database.disconnect
    @database = connect
    restarted = ZeroXDA::Market::Listings::PostgresStore.new(database: @database)

    persisted = restarted.find_listing(listing.id)
    assert_equal BigDecimal("2"), persisted.quantity
    assert_equal BigDecimal("2"), persisted.available_quantity
    assert_equal BigDecimal("0"), persisted.reserved_quantity
    assert_equal BigDecimal("0"), persisted.sold_quantity
    assert_equal BigDecimal("10.12345678"), persisted.price_amount
    assert_equal broker.id, persisted.seller_user_id
    assert_equal [listing.id], restarted.available_listings(sku: "stars_500").map(&:id)
  end

  def test_external_identity_auth_recovers_from_a_stale_pooled_connection
    clock = MutableClock.new
    identifiers = [
      "00000000-0000-4000-8000-000000000021",
      "00000000-0000-4000-8000-000000000022"
    ].each
    service = build_identity_service(@database, clock, -> { identifiers.next })

    @database.connection.synchronize(&:finish)

    authentication = service.authenticate(
      provider: "github",
      provider_user_id: "75973992",
      provider_data: { login: "0x0sky" }
    )

    assert authentication.created
    assert_equal "75973992", authentication.identity.provider_user_id
    assert @database.healthy?
  end

  def test_admin_role_assignment_survives_reconnection
    clock = MutableClock.new
    identifiers = [
      "00000000-0000-4000-8000-000000000011",
      "00000000-0000-4000-8000-000000000012",
      "00000000-0000-4000-8000-000000000013",
      "00000000-0000-4000-8000-000000000014"
    ].each
    store = ZeroXDA::Market::Identity::PostgresStore.new(database: @database)
    service = ZeroXDA::Market::Identity::Service.new(
      store: store,
      clock: clock,
      id_generator: -> { identifiers.next }
    )
    owner = service.authenticate(
      provider: "telegram",
      provider_user_id: 77,
      provider_data: { chat_id: "77", username: "owner" }
    )
    target = service.authenticate(
      provider: "github",
      provider_user_id: "target",
      provider_data: { login: "target_user" }
    )
    admin_service = ZeroXDA::Market::Identity::AdminService.new(
      store: store,
      clock: clock
    )
    admin_service.bootstrap(user_id: owner.user.id)
    admin_service.assign_admin(
      actor_user_id: owner.user.id,
      target_user_id: target.user.id
    )

    @database.disconnect
    @database = connect
    store = ZeroXDA::Market::Identity::PostgresStore.new(database: @database)

    assert_equal "admin", store.find_user(target.user.id).role
  end

  private

  def connect
    ZeroXDA::Market::Adapters::PostgresDatabase.new(
      url: DATABASE_URL,
      max_connections: 2
    )
  end

  def migrate(database)
    ZeroXDA::Market::Adapters::PostgresMigrator.new(
      database: database,
      path: File.expand_path("../db/migrations", __dir__)
    ).migrate!
  end

  def build_application(database, clock, id_generator)
    task_store = ZeroXDA::Market::Adapters::PostgresManualTaskStore.new(database: database)
    provider = ZeroXDA::Market::Providers::ManualProvider.new(
      key: "manual.default",
      clock: clock,
      task_store: task_store
    )
    kernel = ZeroXDA::Market::Core::Kernel.new(
      providers: { "manual.fulfillment" => provider },
      store: ZeroXDA::Market::Adapters::PostgresStore.new(database: database),
      clock: clock,
      id_generator: id_generator
    )
    [kernel, provider]
  end

  def build_identity_service(database, clock, id_generator)
    ZeroXDA::Market::Identity::Service.new(
      store: ZeroXDA::Market::Identity::PostgresStore.new(database: database),
      clock: clock,
      id_generator: id_generator
    )
  end
end
