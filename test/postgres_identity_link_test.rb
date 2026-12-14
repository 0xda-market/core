# frozen_string_literal: true

require_relative "test_helper"
require "securerandom"
require "zero_x_da/market/adapters/postgres_database"
require "zero_x_da/market/adapters/postgres_migrator"
require "zero_x_da/market/identity/postgres_store"
require "zero_x_da/market/identity/service"

class PostgresIdentityLinkTest < Minitest::Test
  def setup
    database_url = ENV["TEST_DATABASE_URL"]
    skip "TEST_DATABASE_URL is not configured" if database_url.to_s.empty?

    @database = ZeroXDA::Market::Adapters::PostgresDatabase.new(url: database_url, max_connections: 1)
    ZeroXDA::Market::Adapters::PostgresMigrator.new(
      database: @database,
      path: File.expand_path("../db/migrations", __dir__)
    ).migrate!
    @store = ZeroXDA::Market::Identity::PostgresStore.new(database: @database)
    @service = ZeroXDA::Market::Identity::Service.new(store: @store)
    @suffix = SecureRandom.hex(8)
    @owner = @service.authenticate(provider: "telegram", provider_user_id: "link-#{@suffix}").user
  end

  def teardown
    @database&.disconnect
  end

  def test_links_and_signs_in_as_the_same_user_in_postgresql
    link = link_to_owner("sub-#{@suffix}", provider_data: { pub_dress: "0x1" })

    assert link.linked
    assert_equal %w[aiaiaiai telegram], link.identities.map(&:provider)
    assert_equal @owner.id, @service.authenticate(provider: "aiaiaiai", provider_user_id: "sub-#{@suffix}").user.id
    refute link_to_owner("sub-#{@suffix}").linked
  end

  def test_conflicts_leave_postgresql_unchanged
    other = @service.authenticate(provider: "aiaiaiai", provider_user_id: "taken-#{@suffix}").user

    elsewhere = assert_raises(ZeroXDA::Market::Core::Conflict) { link_to_owner("taken-#{@suffix}") }
    assert_equal "identity_linked_elsewhere", elsewhere.code
    assert_equal other.id, @store.find_identity(provider: "aiaiaiai", provider_user_id: "taken-#{@suffix}").user_id

    link_to_owner("first-#{@suffix}")
    second = assert_raises(ZeroXDA::Market::Core::Conflict) { link_to_owner("second-#{@suffix}") }
    assert_equal "provider_already_linked", second.code
    assert_nil @store.find_identity(provider: "aiaiaiai", provider_user_id: "second-#{@suffix}")
  end

  private

  def link_to_owner(sub, provider_data: {})
    @service.link(to_provider: "telegram", to_provider_user_id: "link-#{@suffix}",
                  provider: "aiaiaiai", provider_user_id: sub, provider_data: provider_data)
  end
end
