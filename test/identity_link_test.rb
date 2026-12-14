# frozen_string_literal: true

require_relative "test_helper"
require "zero_x_da/market/identity/memory_store"
require "zero_x_da/market/identity/service"

class IdentityLinkTest < Minitest::Test
  def setup
    @store = ZeroXDA::Market::Identity::MemoryStore.new
    @service = ZeroXDA::Market::Identity::Service.new(
      store: @store,
      clock: MutableClock.new,
      id_generator: SequenceIDs.new
    )
    @owner = @service.authenticate(provider: "telegram", provider_user_id: 77).user
  end

  def test_links_another_provider_to_the_owner_and_then_signs_in_as_the_owner
    link = link_to_owner("sub-a", provider_data: { pub_dress: "0x1" })

    assert link.linked
    assert_equal @owner.id, link.user.id
    assert_equal [%w[aiaiaiai sub-a], %w[telegram 77]],
                 link.identities.map { |identity| [identity.provider, identity.provider_user_id] }

    authentication = @service.authenticate(provider: "aiaiaiai", provider_user_id: "sub-a")
    assert_equal @owner.id, authentication.user.id
    refute authentication.created
  end

  def test_linking_again_is_idempotent_and_refreshes_provider_data
    link_to_owner("sub-a", provider_data: { pub_dress: "0x1" })
    again = link_to_owner("sub-a", provider_data: { pub_dress: "0x2" })

    refute again.linked
    assert_equal 2, again.identities.length
    assert_equal "0x2", again.identities.find { |item| item.provider == "aiaiaiai" }.provider_data.fetch("pub_dress")
  end

  def test_never_merges_an_identity_that_belongs_to_another_user
    other = @service.authenticate(provider: "aiaiaiai", provider_user_id: "sub-a").user

    error = assert_raises(ZeroXDA::Market::Core::Conflict) { link_to_owner("sub-a") }

    assert_equal "identity_linked_elsewhere", error.code
    refute_includes error.details.values.map(&:to_s), other.id
    assert_equal [other.id], [@service.authenticate(provider: "aiaiaiai", provider_user_id: "sub-a").user.id]
    assert_equal ["telegram"], @store.identities_for_user(@owner.id).map(&:provider)
  end

  def test_refuses_a_second_identity_of_the_same_provider
    link_to_owner("sub-a")

    error = assert_raises(ZeroXDA::Market::Core::Conflict) { link_to_owner("sub-b") }

    assert_equal "provider_already_linked", error.code
    assert_nil @store.find_identity(provider: "aiaiaiai", provider_user_id: "sub-b")
  end

  def test_requires_an_existing_identity_to_link_to
    assert_raises(ZeroXDA::Market::Core::NotFound) do
      @service.link(to_provider: "telegram", to_provider_user_id: "missing",
                    provider: "aiaiaiai", provider_user_id: "sub-a")
    end
    assert_nil @store.find_identity(provider: "aiaiaiai", provider_user_id: "sub-a")
  end

  def test_refuses_to_link_to_an_inactive_user
    user = @store.find_user(@owner.id)
    @store.replace_user(
      ZeroXDA::Market::Identity::User.new(id: user.id, role: user.role, status: "blocked",
                                          created_at: user.created_at, version: user.version + 1),
      expected_version: user.version
    )

    error = assert_raises(ZeroXDA::Market::Core::Conflict) { link_to_owner("sub-a") }
    assert_equal "user_not_active", error.code
  end

  def test_validates_both_identities
    assert_raises(ArgumentError) do
      @service.link(to_provider: "Telegram", to_provider_user_id: 77, provider: "aiaiaiai", provider_user_id: "x")
    end
    assert_raises(ArgumentError) do
      @service.link(to_provider: "telegram", to_provider_user_id: 77, provider: "aiaiaiai", provider_user_id: "")
    end
  end

  private

  def link_to_owner(sub, provider_data: {})
    @service.link(to_provider: "telegram", to_provider_user_id: "77",
                  provider: "aiaiaiai", provider_user_id: sub, provider_data: provider_data)
  end
end
