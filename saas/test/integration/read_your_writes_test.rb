require "test_helper"

# Fresh-After through the whole stack: a browser's form write and its redirected read, and an API client's write
# and the read that echoes its token. Deployment::ReadYourWritesTest covers the resolver's choices one by one.
class ReadYourWritesTest < ActionDispatch::IntegrationTest
  FreshAfter = Deployment::FreshAfter
  TURBO_STREAM_ACCEPT = "text/vnd.turbo-stream.html, text/html, application/xhtml+xml" # What @rails/request.js sends

  setup do
    FreshAfter::PrimaryFallbackBreaker.reset
    FreshAfter.stubs(:executed_gtid_set).returns(ApplicationRecord.connection.quote("#{server_uuid}:1-77"))
    @account_path = "/#{ActiveRecord::FixtureSet.identify("37signals")}"
  end

  test "a browser's write sets the token cookie on its redirect, and the read it lands on claims nothing" do
    sign_in_as :kevin

    post board_cards_path(boards(:writebook))
    assert_response :redirect

    cookie = set_cookie
    assert_match FreshAfter::TOKEN_FORMAT, cookie[/\A#{FreshAfter::COOKIE}=([^;]+)/, 1]
    assert_match(/; path=#{@account_path}(;|\z)/i, cookie)
    assert_match(/; max-age=15(;|\z)/i, cookie)
    assert_match(/; httponly(;|\z)/i, cookie)
    assert_match(/; samesite=lax(;|\z)/i, cookie)
    assert_match FreshAfter::TOKEN_FORMAT, response.headers[FreshAfter::HEADER]

    reads = []
    ActiveSupport::Notifications.subscribed(->(*, payload) { reads << payload }, "read.fresh_after") { follow_redirect! }
    assert_response :success
    assert_equal [ { freshness: :fresh, source: :replica, carrier: :cookie } ], reads, "the cookie came back and was checked"
    assert_nil response.headers[FreshAfter::FRESHNESS_HEADER], "a cookie may be short of a write, so its read claims nothing"
    assert_not_includes response.headers["Vary"].to_s, FreshAfter::HEADER, "a cookie's answer doesn't split caches"
  end

  test "a browser's next write replaces its one token cookie" do
    sign_in_as :kevin

    post board_cards_path(boards(:writebook))
    post board_cards_path(boards(:writebook))

    assert_equal 1, Array(response.headers["Set-Cookie"]).flat_map { it.split("\n") }.count { it.start_with?("_fresh_after") }
    assert_match(/\A#{FreshAfter::COOKIE}=/, set_cookie)
    assert_equal 1, cookies.to_hash.keys.count { it.start_with?("_fresh_after") }, "the jar holds one token cookie"
  end

  test "a browser's write leaves its session signed in, and drops what older sessions carried for the replica" do
    sign_in_as :kevin

    post board_cards_path(boards(:writebook))
    follow_redirect!

    assert_response :success, "still signed in"
    assert_nil session[:last_txn]
    assert_nil session[:last_write]
  end

  test "an API client's write answers a token, and its read echoing it is fresh" do
    post board_cards_path(boards(:writebook), format: :json), params: { card: { title: "Fresh" } }, env: bearer(:davids_api_token), as: :json
    assert_response :created

    token = response.headers[FreshAfter::HEADER]
    assert_match FreshAfter::TOKEN_FORMAT, token
    assert_nil set_cookie, "an API client gets no cookie"

    get response.headers["Location"], env: bearer(:davids_api_token).merge("HTTP_FRESH_AFTER" => token)
    assert_response :success
    assert_equal "fresh", response.headers[FreshAfter::FRESHNESS_HEADER]
    assert_includes response.headers["Vary"], FreshAfter::HEADER
  end

  test "a card page's read beacon mints no token, and leaves the cookie an earlier write set" do
    sign_in_as :kevin
    post board_cards_path(boards(:writebook))
    token = cookies[FreshAfter::COOKIE]
    assert_match FreshAfter::TOKEN_FORMAT, token

    minted = 0
    ActiveSupport::Notifications.subscribed(->(*) { minted += 1 }, "minted.fresh_after") do
      post card_reading_path(cards(:logo)), headers: { "Accept" => TURBO_STREAM_ACCEPT }
    end

    assert_response :success
    assert_equal "text/vnd.turbo-stream.html", response.media_type
    assert notifications(:logo_assignment_kevin).reload.read?, "the beacon marked the card read"
    assert_equal 0, minted
    assert_nil response.headers[FreshAfter::HEADER]
    assert_nil set_cookie, "the beacon neither replaces nor clears the cookie"
    assert_equal token, cookies[FreshAfter::COOKIE]
  end

  test "marking a card unread still mints a token" do
    sign_in_as :kevin

    delete card_reading_path(cards(:logo)), headers: { "Accept" => TURBO_STREAM_ACCEPT }

    assert_response :success
    assert_match FreshAfter::TOKEN_FORMAT, response.headers[FreshAfter::HEADER]
    assert_match FreshAfter::TOKEN_FORMAT, set_cookie.to_s[/\A#{FreshAfter::COOKIE}=([^;]+)/, 1]
  end

  test "an API client's mark-read of a card still answers a token" do
    post card_reading_path(cards(:logo), format: :json), env: bearer(:davids_api_token)

    assert_response :created
    assert_match FreshAfter::TOKEN_FORMAT, response.headers[FreshAfter::HEADER]
  end

  test "a stale answer is kept out of every cache and can't be revalidated" do
    token = write_as_api_client
    FreshAfter::ReplicaCheck.any_instance.stubs(:fresh?).returns(false)
    FreshAfter::PrimaryFallbackBreaker.stubs(:allow?).returns(false)

    get card_path(cards(:logo), format: :json), env: bearer(:davids_api_token).merge("HTTP_FRESH_AFTER" => token)

    assert_response :success
    assert_equal "stale", response.headers[FreshAfter::FRESHNESS_HEADER]
    assert_equal "private, no-store", response.headers["Cache-Control"]
    assert_nil response.headers["ETag"]
    assert_nil response.headers["Last-Modified"]
  end

  test "a read without a token answers no Freshness and doesn't vary on Fresh-After" do
    get card_path(cards(:logo), format: :json), env: bearer(:davids_api_token)

    assert_response :success
    assert_nil response.headers[FreshAfter::FRESHNESS_HEADER]
    assert_not_includes response.headers["Vary"].to_s, FreshAfter::HEADER
  end

  test "a token survives a change of access token in the same account" do
    token = write_as_api_client
    other = identities(:david).access_tokens.create!(permission: :write, description: "Another")

    get card_path(cards(:logo), format: :json), env: { "HTTP_AUTHORIZATION" => "Bearer #{other.token}", "HTTP_FRESH_AFTER" => token }

    assert_response :success
    assert_equal "fresh", response.headers[FreshAfter::FRESHNESS_HEADER]
  end

  test "outside any account, a read answers nothing" do
    token = write_as_api_client

    untenanted do
      get my_identity_path(format: :json), env: bearer(:davids_api_token).merge("HTTP_FRESH_AFTER" => token)
    end

    assert_response :success
    assert_nil response.headers[FreshAfter::FRESHNESS_HEADER]
  end

  private
    def write_as_api_client
      post board_cards_path(boards(:writebook), format: :json), params: { card: { title: "Fresh" } }, env: bearer(:davids_api_token), as: :json
      response.headers[FreshAfter::HEADER].tap { assert it }
    end

    def bearer(token)
      { "HTTP_AUTHORIZATION" => "Bearer #{identity_access_tokens(token).token}" }
    end

    def set_cookie
      Array(response.headers["Set-Cookie"]).flat_map { it.split("\n") }.find { it.start_with?("#{FreshAfter::COOKIE}=") }
    end

    def server_uuid
      ApplicationRecord.connection.select_value("SELECT @@server_uuid")
    end
end
