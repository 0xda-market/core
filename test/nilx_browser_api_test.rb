# frozen_string_literal: true
# © 2026 aiaiaiai · aiaiaiai.org
# SPDX-License-Identifier: MIT
require "minitest/autorun"
require "rack/mock"
require_relative "../lib/zero_x_da/market/transport/nilx_browser_api"

class NilxBrowserAPITest < Minitest::Test
  class Store
    def initialize
      @rows = {}
      @lock = Mutex.new
    end
    def put(key, kind, context, expiry)
      @lock.synchronize { @rows[[key, kind]] = [context, expiry] }
    end
    def consume(key, kind, now)
      @lock.synchronize do
        row = @rows.delete([key, kind])
        row&.last.to_i > now ? row.first : nil
      end
    end
    def read(key, kind, now)
      row = @rows[[key, kind]]
      row&.last.to_i > now ? row.first : nil
    end
  end

  def setup
    @now = 1000
    @calls = []
    identity = Object.new
    calls = @calls
    identity.define_singleton_method(:authenticate) do |**input|
      calls << input
      Struct.new(:user).new(Struct.new(:id).new("market-person"))
    end
    @ion = Object.new
    @ion.define_singleton_method(:checkout) do |context, buy:|
      calls << [context.fetch("market_user_id"), buy]
      { status: "pending" }
    end
    @ion.define_singleton_method(:receipt) { |_subject| nil }
    @client = Rack::MockRequest.new(ZeroXDA::Market::Transport::NilxBrowserAPI.new(
      store: Store.new, identity_service: identity, ion: @ion, token: "a" * 32, clock: -> { @now }
    ))
    @context = { subject: "b" * 64, point: "золоті", seeds: "400", avaia: { longitude: 30.5, latitude: 50.4 } }
  end

  def test_ion_never_accepts_browser_receipts_or_buyer_overrides
    assert_equal 401, @client.get("/ion").status
    assert_equal 401, @client.post("/ion/receipt").status
    @context.merge!(visit_id: "v" * 43, recipient: "0x0sky", return_path: "/")
    cookie = exchange(JSON.parse(issue.body).fetch("code"))["set-cookie"].split(";").first
    headers = { "HTTP_COOKIE" => cookie, "HTTP_ORIGIN" => "https://0xda-market.nilx.one",
                "CONTENT_TYPE" => "application/json" }
    body = { sku: "0x1_xping_ion", amount: "11.99", currency: "USDT" }
    assert_equal 403, @client.post("/ion", headers.merge(input: JSON.generate(body))).status
    headers["HTTP_X_MARKET_CSRF"] = "1"
    [body.merge(amount: "1"), body.merge(subject: "other"), body.merge(status: "paid")].each do |bad|
      assert_equal 422, @client.post("/ion", headers.merge(input: JSON.generate(bad))).status
    end
    assert_equal 200, @client.post("/ion", headers.merge(input: JSON.generate(body))).status
    assert_equal ["market-person", true], @calls.last
  end

  def issue
    @client.post("/handoffs", "HTTP_AUTHORIZATION" => "Bearer #{'a' * 32}",
      "CONTENT_TYPE" => "application/json", input: JSON.generate(@context))
  end

  def exchange(code, origin = "https://nilx.one")
    @client.post("/exchange", "HTTP_ORIGIN" => origin,
      "CONTENT_TYPE" => "application/x-www-form-urlencoded", input: "code=#{code}")
  end

  def test_paid_pickup_hint_requires_a_complete_trusted_visit
    @context[:pickup_order_id] = "paid-order-123"
    assert_equal 422, issue.status
    @context.merge!(visit_id: "v" * 43, recipient: "0x0sky", return_path: "/telegram/")
    code = JSON.parse(issue.body).fetch("code")
    cookie = exchange(code)["set-cookie"].split(";").first
    view = JSON.parse(@client.get("/session", "HTTP_COOKIE" => cookie).body)
    assert_equal "paid-order-123", view["pickup_order_id"]
    refute view.key?("recipient")
    refute view.key?("entitlement")
    @context[:pickup_order_id] = "../other"
    assert_equal 422, issue.status
  end

  def test_requires_service_authentication_and_trusted_browser_origin
    assert_equal 401, @client.post("/handoffs", input: JSON.generate(@context)).status
    code = JSON.parse(issue.body).fetch("code")
    assert_equal 403, exchange(code, "https://evil.example").status
    assert_empty @calls
    assert_equal 303, exchange(code).status
  end

  def test_single_use_exchange_and_private_session_projection
    issued = issue
    assert_equal 201, issued.status
    code = JSON.parse(issued.body).fetch("code")
    accepted = exchange(code)
    assert_equal 303, accepted.status
    assert_match(%r{https://0xda-market.nilx.one/}, accepted["location"])
    assert_equal 401, exchange(code).status
    cookie = accepted["set-cookie"].split(";").first
    session = @client.get("/session", "HTTP_COOKIE" => cookie)
    view = JSON.parse(session.body)
    assert_equal "400", view["seeds"]
    assert_equal "client_display", view["seeds_authority"]
    refute view.key?("subject")
    refute view.key?("market_user_id")
    assert_equal [{ provider: "nilx", provider_user_id: "b" * 64 }], @calls
    @now += 1800
    assert_equal 401, @client.get("/session", "HTTP_COOKIE" => cookie).status
  end

  def test_authenticated_identity_snapshot_is_display_only_not_checkout_authority
    @context[:seeds] = "640"
    @context[:seeds_authority] = "identity_snapshot"
    code = JSON.parse(issue.body).fetch("code")
    accepted = exchange(code)
    assert_equal 303, accepted.status
    cookie = accepted["set-cookie"].split(";").first
    session = @client.get("/session", "HTTP_COOKIE" => cookie)
    view = JSON.parse(session.body)
    assert_equal "640", view["seeds"]
    assert_equal "identity_snapshot", view["seeds_authority"]
    refute view.key?("balance_debit_authorized")
    refute view.key?("entitlement")
  end

  def test_invalid_authority_is_refused_and_legacy_remains_display_only
    @context[:seeds_authority] = "customer_verified"
    assert_equal 422, issue.status
    @context.delete(:seeds_authority)
    code = JSON.parse(issue.body).fetch("code")
    accepted = exchange(code)
    session = @client.get("/session", "HTTP_COOKIE" => accepted["set-cookie"].split(";").first)
    assert_equal "client_display", JSON.parse(session.body)["seeds_authority"]
  end

  def test_expired_codes_and_invalid_context_are_rejected
    code = JSON.parse(issue.body).fetch("code")
    @now += 60
    assert_equal 401, exchange(code).status
    @context[:point] = "//evil.example"
    assert_equal 422, issue.status
    assert_empty @calls
  end
end
