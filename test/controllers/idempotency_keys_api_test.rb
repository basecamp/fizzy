require "test_helper"

# Card and comment creates a client can send again under the same Idempotency-Key (IdempotencyKeys,
# IdempotentRequest), through each way a first attempt can end.
class IdempotencyKeysApiTest < ActionDispatch::IntegrationTest
  include IdempotencyTestHelper

  setup do
    @board = boards(:writebook)
  end

  test "a resent card create gets the first card back, made once" do
    assert_difference -> { Card.count }, +1 do
      create_card key: "k-1"
      assert_response :created
      first = response.parsed_body

      create_card key: "k-1"
      assert_response :created
      assert_equal "true", response.headers["Idempotent-Replayed"]
      assert_equal first["id"], response.parsed_body["id"]
      assert_equal card_path(Card.find(first["id"]), format: :json), response.headers["Location"]
    end
  end

  test "a resent comment create gets the first comment back, made once" do
    assert_difference -> { Comment.count }, +1 do
      create_comment key: "k-1"
      first = response.parsed_body["id"]

      create_comment key: "k-1"
      assert_response :created
      assert_equal "true", response.headers["Idempotent-Replayed"]
      assert_equal first, response.parsed_body["id"]
    end
  end

  test "creates without a key don't dedupe" do
    assert_difference -> { Card.count }, +2 do
      2.times { create_card }
    end
  end

  test "a replay shows the card as it is now" do
    create_card key: "k-1"
    Card.find(response.parsed_body["id"]).update_column(:title, "Renamed")

    create_card key: "k-1"
    assert_equal "Renamed", response.parsed_body["title"]
  end

  test "a replay of a card since deleted is not found, and isn't made again" do
    create_card key: "k-1"
    Card.find(response.parsed_body["id"]).destroy!

    assert_no_difference -> { Card.count } do
      create_card key: "k-1"
    end
    assert_response :not_found
  end

  test "a create refused by a precondition lets its key go" do
    card = cards(:logo)
    card.update_column :status, "drafted"
    create_comment key: "k-1", card: card
    assert_response :forbidden

    card.update_column :status, "published"
    assert_difference -> { Comment.count }, +1 do
      create_comment key: "k-1", card: card
    end
    assert_response :created
  end

  test "a resend shows what the first attempt made, though a create-only precondition would now refuse it" do
    card = cards(:logo)
    create_comment key: "k-1", card: card
    first = response.parsed_body["id"]

    card.update_column :status, "drafted"
    assert_no_difference -> { Comment.count } do
      create_comment key: "k-1", card: card
    end
    assert_response :created
    assert_equal "true", response.headers["Idempotent-Replayed"]
    assert_equal first, response.parsed_body["id"]
  end

  test "an attempt whose writes fail lets its key go, so its resend runs" do
    Card.any_instance.stubs(:save!).raises(ActiveRecord::LockWaitTimeout)

    assert_no_difference -> { Card.count } do
      assert_raises(ActiveRecord::LockWaitTimeout) { create_card key: "k-1" }
    end

    Card.any_instance.unstub(:save!)
    assert_difference -> { Card.count }, +1 do
      create_card key: "k-1"
    end
    assert_response :created
    assert_nil response.headers["Idempotent-Replayed"]
  end

  test "a key sent with another request is refused" do
    create_card key: "k-1"

    assert_no_difference -> { Card.count } do
      create_card key: "k-1", title: "Something else"
    end
    assert_refused :unprocessable_entity, "idempotency_key_reused"
  end

  test "a key sent to another board is refused, so it can't show a card from the first" do
    create_card key: "k-1"

    other = Current.set(user: users(:david)) { Board.create!(name: "Other", creator: users(:david)) }
    create_card key: "k-1", board: other
    assert_refused :unprocessable_entity, "idempotency_key_reused"
  end

  test "a resend while the first attempt is still running is told to send again, and never runs" do
    hold_marker_in_progress
    create_card key: "k-1"
    assert_response :created

    assert_no_difference -> { Card.count } do
      create_card key: "k-1"
    end
    assert_refused :conflict, "idempotency_in_progress"
    assert_equal "1", response.headers["Retry-After"]
  end

  test "a crash between the commit and the marker's update ends in an unknown outcome, never a second card" do
    hold_marker_in_progress
    create_card key: "k-1"
    travel IdempotentRequest::IN_FLIGHT_LIMIT + 1.second

    assert_no_difference -> { Card.count } do
      create_card key: "k-1"
    end
    assert_refused :conflict, "idempotency_outcome_unknown"
    assert_nil response.headers["Retry-After"]
  end

  test "a dated key older than the window is refused without running" do
    assert_no_difference -> { Card.count } do
      create_card key: uuid_v7(at: IdempotentRequest.window.ago - 1.second)
    end
    assert_refused :gone, "idempotency_key_expired"
  end

  test "a dated key minted before the action honored keys is refused when there's no marker for it" do
    with_idempotency_settings honored_since: 1.minute.ago do
      assert_no_difference -> { Card.count } do
        create_card key: uuid_v7(at: 2.minutes.ago)
      end
      assert_refused :gone, "idempotency_key_expired"

      create_card key: uuid_v7
      assert_response :created
    end
  end

  test "the store being unavailable refuses a keyed create without running it" do
    SolidCache::Entry.stubs(:insert!).raises(ActiveRecord::ConnectionNotEstablished)

    assert_no_difference -> { Card.count } do
      create_card key: "k-1"
    end
    assert_refused :service_unavailable, "idempotency_unavailable"
    assert_equal "1", response.headers["Retry-After"]

    create_card
    assert_response :created, "an unkeyed create doesn't touch the store"
  end

  test "a key is its own token's" do
    other = identities(:david).access_tokens.create!(permission: :write, description: "Another")

    assert_difference -> { Card.count }, +2 do
      create_card key: "k-1"
      create_card key: "k-1", token: other.token
    end
  end

  test "an invalid key is refused" do
    assert_no_difference -> { Card.count } do
      create_card key: "a b"
    end
    assert_refused :bad_request, "idempotency_key_invalid"
  end

  test "a quoted key is the same key as its bare form" do
    create_card key: "k-1"
    create_card key: %("k-1")

    assert_equal "true", response.headers["Idempotent-Replayed"]
  end

  test "a browser's create ignores the header" do
    sign_in_as :kevin

    assert_difference -> { Card.count }, +1 do
      post board_cards_path(@board), headers: { "Idempotency-Key" => "a b" }
    end
    assert_response :redirect
  end

  test "while nothing advertises, no response says keys are honored, and other creates ignore keys" do
    create_card key: "k-1"
    assert_nil response.headers["Idempotency-Key-Honored"]

    untenanted { get my_identity_path(format: :json), env: bearer }
    assert_nil response.headers["Idempotency-Key-Honored"]

    assert_difference -> { Board.count }, +1 do
      post boards_path(format: :json), params: { board: { name: "Keyed" } }, as: :json, env: bearer, headers: { "Idempotency-Key" => "a b" }
    end
  end

  test "once an action advertises, it and the identity endpoint say so, and creates that don't honor keys, direct uploads among them, refuse a keyed one" do
    with_idempotency_settings advertise: true do
      create_card
      assert_equal "?1", response.headers["Idempotency-Key-Honored"]

      untenanted { get my_identity_path(format: :json), env: bearer }
      assert_equal "?1", response.headers["Idempotency-Key-Honored"]

      assert_no_difference -> { Board.count } do
        post boards_path(format: :json), params: { board: { name: "Keyed" } }, as: :json, env: bearer, headers: { "Idempotency-Key" => uuid_v7 }
      end
      assert_refused :bad_request, "idempotency_unsupported"

      assert_no_difference -> { ActiveStorage::Blob.count } do
        post rails_direct_uploads_path, as: :json, env: bearer, headers: { "Idempotency-Key" => uuid_v7 },
          params: { blob: { filename: "screenshot.png", byte_size: 12345, checksum: "GQ5SqLsM7ylnji0Wgd9wNC==", content_type: "image/png" } }
      end
      assert_refused :bad_request, "idempotency_unsupported"

      assert_difference -> { Board.count }, +1 do
        post boards_path(format: :json), params: { board: { name: "Unkeyed" } }, as: :json, env: bearer
      end
    end
  end

  private
    def create_card(key: nil, board: @board, token: identity_access_tokens(:davids_api_token).token, title: "Get magic supplies")
      post board_cards_path(board, format: :json), as: :json, env: bearer(token),
        params: { card: { title: title } }, headers: key ? { "Idempotency-Key" => key } : {}
    end

    def create_comment(key: nil, card: cards(:logo))
      post card_comments_path(card, format: :json), as: :json, env: bearer,
        params: { comment: { body: "Looks good" } }, headers: key ? { "Idempotency-Key" => key } : {}
    end

    def bearer(token = identity_access_tokens(:davids_api_token).token)
      { "HTTP_AUTHORIZATION" => "Bearer #{token}" }
    end

    def assert_refused(status, code)
      assert_response status
      assert_equal code, response.parsed_body["code"]
      assert response.parsed_body["error"].present?
      assert_nil response.headers["Idempotent-Replayed"]
    end

    # What an attempt still running looks like to its resend, and what a worker that died after
    # committing leaves behind: a marker never moved past in progress.
    def hold_marker_in_progress
      IdempotentRequest::EntryStore.any_instance.stubs(:replace).raises(IdempotentRequest::Unavailable, "store lost")
    end

    def with_idempotency_settings(**settings)
      actions = Rails.configuration.x.idempotency.actions
      Rails.configuration.x.idempotency.actions = actions.merge("cards#create" => actions["cards#create"].merge(settings))
      yield
    ensure
      Rails.configuration.x.idempotency.actions = actions
    end
end
