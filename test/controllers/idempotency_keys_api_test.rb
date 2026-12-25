require "test_helper"

# API creates a client can send again under the same Idempotency-Key (IdempotencyKeys,
# IdempotentRequest), through each way a first attempt can end and each shape of answer a resend gets.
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

  test "a dated key up to the window ahead is honored, and one dated further ahead is refused without running" do
    freeze_time

    create_card key: uuid_v7(at: IdempotentRequest.window.from_now)
    assert_response :created

    assert_no_difference -> { Card.count } do
      create_card key: uuid_v7(at: IdempotentRequest.window.from_now + 1.second)
    end
    assert_refused :bad_request, "idempotency_key_invalid"
    assert_equal "This key is dated more than #{IdempotentRequest.window.inspect} ahead. Check the clock that minted it.", response.parsed_body["error"]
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
    [ "a b", "" ].each do |key|
      assert_no_difference -> { Card.count } do
        create_card key: key
      end
      assert_refused :bad_request, "idempotency_key_invalid"
    end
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

  test "a resent toggle answers as the first did, and doesn't toggle back" do
    card = cards(:logo)
    assignee = card.board.users.active.find { !card.assigned_to?(it) }

    2.times do
      post card_assignments_path(card, format: :json), params: { assignee_id: assignee.id }, as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }
      assert_response :no_content
    end

    assert card.reload.assigned_to?(assignee)
    assert_equal "true", response.headers["Idempotent-Replayed"]
  end

  test "a resent toggle on a draft, which records no event, doesn't toggle back either" do
    card = cards(:logo)
    card.update_column :status, "drafted"
    assignee = card.board.users.active.find { !card.assigned_to?(it) }

    2.times do
      post card_assignments_path(card, format: :json), params: { assignee_id: assignee.id }, as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }
      assert_response :no_content
    end

    assert card.reload.assigned_to?(assignee)
    assert_equal "true", response.headers["Idempotent-Replayed"]
  end

  test "a resent bodiless create answers with the first status, and runs once" do
    card = cards(:logo)

    assert_difference -> { card.reload.events.count }, +1 do
      2.times do
        post card_closure_path(card, format: :json), as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }
        assert_response :no_content
      end
    end
    assert_equal "true", response.headers["Idempotent-Replayed"]
  end

  test "a resend is checked against the user's access as it stands now" do
    card = cards(:logo)
    post card_closure_path(card, format: :json), as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }
    assert_response :no_content

    card.board.update_column :all_access, false
    card.board.accesses.revoke_from users(:david)
    post card_closure_path(card, format: :json), as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }
    assert_response :not_found
    assert_nil response.headers["Idempotent-Replayed"]
  end

  test "writes that fail in their transaction let the key go, so the resend runs" do
    card = cards(:logo)

    2.times do
      post card_assignments_path(card, format: :json), params: { assignee_id: "missing" }, as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }
      assert_response :not_found
      assert_nil response.headers["Idempotent-Replayed"]
    end
  end

  test "a not-found raised outside idempotently leaves the outcome unknown, since writes may have landed before it" do
    card = cards(:logo)

    post card_triage_path(card, format: :json), params: { column_id: "missing" }, as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }
    assert_response :not_found

    post card_triage_path(card, format: :json), params: { column_id: "missing" }, as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }
    assert_refused :conflict, "idempotency_outcome_unknown"
  end

  test "an action that fails once it has started leaves the outcome unknown" do
    card = cards(:logo)
    Card.any_instance.stubs(:close).raises(ActiveRecord::LockWaitTimeout)
    assert_raises(ActiveRecord::LockWaitTimeout) do
      post card_closure_path(card, format: :json), as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }
    end

    Card.any_instance.unstub(:close)
    post card_closure_path(card, format: :json), as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }
    assert_refused :conflict, "idempotency_outcome_unknown"
  end

  test "an action that answers 422 lets its key go" do
    sign_in_as :kevin
    post board_webhooks_path(@board, format: :json), as: :json, headers: { "Idempotency-Key" => "k-1" },
      params: { webhook: { name: "Hook", url: "not a url" } }
    assert_response :unprocessable_entity

    assert_difference -> { Webhook.count }, +1 do
      post board_webhooks_path(@board, format: :json), as: :json, headers: { "Idempotency-Key" => "k-2" },
        params: { webhook: { name: "Hook", url: "https://example.com/hook" } }
    end
    assert_response :created

    post board_webhooks_path(@board, format: :json), as: :json, headers: { "Idempotency-Key" => "k-1" },
      params: { webhook: { name: "Hook", url: "not a url" } }
    assert_response :unprocessable_entity
    assert_nil response.headers["Idempotent-Replayed"]
  end

  test "an action that answers 422 after a write committed leaves the outcome unknown, and doesn't write again" do
    card = cards(:logo)
    assignee = card.board.users.active.find { !card.assigned_to?(it) }
    # The assignment saves, but the action takes it for one that didn't, and refuses the request.
    Assignment.any_instance.stubs(:persisted?).returns(false)

    assert_difference -> { card.assignments.count }, +1 do
      post card_assignments_path(card, format: :json), params: { assignee_id: assignee.id }, as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }
      assert_response :unprocessable_entity

      Assignment.any_instance.unstub(:persisted?)
      post card_assignments_path(card, format: :json), params: { assignee_id: assignee.id }, as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }
      assert_refused :conflict, "idempotency_outcome_unknown"
    end
    assert card.reload.assigned_to?(assignee)
  end

  test "the same key with another unparsed body, media type or Accept is a different request" do
    card = cards(:logo)

    post card_pin_path(card, format: :json), params: "one", env: bearer, headers: { "Content-Type" => "text/plain", "Idempotency-Key" => "k-1" }
    assert_response :success
    post card_pin_path(card, format: :json), params: "one", env: bearer, headers: { "Content-Type" => "text/plain", "Idempotency-Key" => "k-1" }
    assert_equal "true", response.headers["Idempotent-Replayed"]
    post card_pin_path(card, format: :json), params: "two", env: bearer, headers: { "Content-Type" => "text/plain", "Idempotency-Key" => "k-1" }
    assert_refused :unprocessable_entity, "idempotency_key_reused"

    assert_difference -> { Card.count }, +2 do
      create_card key: "k-2"
      post board_cards_path(@board, format: :json), params: { card: { title: "Get magic supplies" } }, env: bearer, headers: { "Idempotency-Key" => "k-2" }
      assert_refused :unprocessable_entity, "idempotency_key_reused"

      post board_cards_path(@board), params: { card: { title: "Accept" } }.to_json, env: bearer,
        headers: { "Content-Type" => "application/json", "Accept" => "application/json", "Idempotency-Key" => "k-3" }
      assert_response :created
      post board_cards_path(@board), params: { card: { title: "Accept" } }.to_json, env: bearer,
        headers: { "Content-Type" => "application/json", "Accept" => "application/json, text/html", "Idempotency-Key" => "k-3" }
      assert_refused :unprocessable_entity, "idempotency_key_reused"
    end
  end

  test "a created record is shown again on a resend" do
    sign_in_as :kevin
    card = cards(:logo)

    [
      [ boards_path(format: :json), { board: { name: "Keyed" } }, -> { Board.count } ],
      [ board_columns_path(@board, format: :json), { column: { name: "Keyed" } }, -> { Column.count } ],
      [ card_steps_path(card, format: :json), { step: { content: "Keyed" } }, -> { Step.count } ],
      [ card_reactions_path(card, format: :json), { reaction: { content: "👍" } }, -> { Reaction.count } ],
      [ card_comment_reactions_path(card, comments(:logo_agreement_jz), format: :json), { reaction: { content: "👍" } }, -> { Reaction.count } ],
      [ account_exports_path(format: :json), {}, -> { Account::Export.count } ],
      [ user_data_exports_path(users(:kevin), format: :json), {}, -> { User::DataExport.count } ]
    ].each do |path, params, count|
      assert_difference count, +1, path do
        post path, params: params, as: :json, headers: { "Idempotency-Key" => "k-#{path}" }
        assert_response :created, path
        first = response.parsed_body["id"]

        post path, params: params, as: :json, headers: { "Idempotency-Key" => "k-#{path}" }
        assert_response :created, path
        assert_equal "true", response.headers["Idempotent-Replayed"], path
        assert_equal first, response.parsed_body["id"], path
      end
    end
  end

  test "a resent publication or activation shows the board or webhook as it is now" do
    sign_in_as :kevin

    2.times { post board_publication_path(@board, format: :json), as: :json, headers: { "Idempotency-Key" => "k-1" } }
    assert_response :created
    assert_equal "true", response.headers["Idempotent-Replayed"]
    assert_equal @board.id, response.parsed_body["id"]

    webhook = webhooks(:inactive)
    post board_webhook_activation_path(webhook.board, webhook, format: :json), as: :json, headers: { "Idempotency-Key" => "k-1" }
    webhook.update_column :name, "Renamed"
    post board_webhook_activation_path(webhook.board, webhook, format: :json), as: :json, headers: { "Idempotency-Key" => "k-1" }
    assert_response :created
    assert_equal "Renamed", response.parsed_body["name"]
  end

  test "a resend skips an export limit the first attempt reached" do
    sign_in_as :kevin
    (Users::DataExportsController::CURRENT_EXPORT_LIMIT - 1).times { users(:kevin).data_exports.create!(account: accounts("37s")) }

    assert_difference -> { User::DataExport.count }, +1 do
      2.times do
        post user_data_exports_path(users(:kevin), format: :json), as: :json, headers: { "Idempotency-Key" => "k-1" }
        assert_response :created
      end
    end
    assert_equal "true", response.headers["Idempotent-Replayed"]
  end

  test "a resent direct upload gets the first blob back" do
    params = { blob: { filename: "screenshot.png", byte_size: 12345, checksum: "GQ5SqLsM7ylnji0Wgd9wNC==", content_type: "image/png" } }

    assert_difference -> { ActiveStorage::Blob.count }, +1 do
      post rails_direct_uploads_path, as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }, params: params
      first = response.parsed_body["signed_id"]

      post rails_direct_uploads_path, as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" }, params: params
      assert_response :ok
      assert_equal "true", response.headers["Idempotent-Replayed"]
      assert_equal first, response.parsed_body["signed_id"]
      assert response.parsed_body.dig("direct_upload", "url").present?
    end
  end

  test "a secret shown once isn't shown again: its resend is refused, and nothing is made twice" do
    assert_difference -> { Identity::AccessToken.count }, +1 do
      2.times do
        untenanted do
          post my_access_tokens_path(format: :json), as: :json, env: bearer, headers: { "Idempotency-Key" => "k-1" },
            params: { access_token: { description: "Keyed", permission: "read" } }
        end
      end
    end
    assert_refused :conflict, "idempotency_unreplayable"
  end

  test "while keys aren't advertised, no response says they're honored, and actions that don't honor them ignore keys" do
    create_card key: "k-1"
    assert_nil response.headers["Idempotency-Key-Honored"]

    untenanted { get my_identity_path(format: :json), env: bearer }
    assert_nil response.headers["Idempotency-Key-Honored"]

    with_idempotency_settings disabled: [ "cards#create" ] do
      assert_difference -> { Card.count }, +2 do
        2.times { create_card key: "k-2" }
      end
    end
  end

  test "once keys are advertised, every response says so, and actions that don't honor them refuse a keyed POST" do
    with_idempotency_settings advertise: true, honored_since: 1.hour.ago do
      create_card
      assert_equal "?1", response.headers["Idempotency-Key-Honored"]

      get card_path(cards(:logo), format: :json), env: bearer
      assert_response :ok
      assert_equal "?1", response.headers["Idempotency-Key-Honored"]

      post card_watch_path(cards(:logo), format: :json), as: :json, env: bearer
      assert_response :no_content
      assert_equal "?1", response.headers["Idempotency-Key-Honored"]

      untenanted { get my_identity_path(format: :json), env: bearer }
      assert_equal "?1", response.headers["Idempotency-Key-Honored"]

      with_idempotency_settings disabled: [ "cards#create" ] do
        assert_no_difference -> { Card.count } do
          create_card key: uuid_v7
        end
        assert_refused :bad_request, "idempotency_unsupported"
        assert_equal "?1", response.headers["Idempotency-Key-Honored"]

        create_card
        assert_response :created
      end

      untenanted do
        post session_path(format: :json), params: { email_address: identities(:david).email_address }, as: :json, headers: { "Idempotency-Key" => uuid_v7 }
      end
      assert_refused :bad_request, "idempotency_unsupported"
    end
  end

  private
    def create_card(key: nil, board: @board, token: identity_access_tokens(:davids_api_token).token, title: "Get magic supplies")
      post board_cards_path(board, format: :json), as: :json, env: bearer(token),
        params: { card: { title: title } }, headers: key.nil? ? {} : { "Idempotency-Key" => key }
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
      config = Rails.configuration.x.idempotency
      previous = settings.keys.index_with { config.public_send(it) }
      settings.each { |name, value| config.public_send("#{name}=", name == :disabled ? value.to_set : value) }
      yield
    ensure
      previous.each { |name, value| config.public_send("#{name}=", value) }
    end
end
