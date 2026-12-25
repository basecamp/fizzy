require "test_helper"

class IdempotentRequestTest < ActiveSupport::TestCase
  include IdempotencyTestHelper

  setup do
    @recording = cards(:logo)
  end

  test "a second attempt at a key while the first runs is told it's in progress, and later that its outcome is unknown" do
    first = attempt
    assert_nil first.start

    assert_raises(IdempotentRequest::InProgress) { attempt.start }

    travel IdempotentRequest::IN_FLIGHT_LIMIT + 1.second
    assert_raises(IdempotentRequest::OutcomeUnknown) { attempt.start }
  end

  test "an attempt that recorded hands its recording to the next" do
    first = attempt
    first.start
    first.run { first.record { @recording }; created }

    assert_equal created, attempt.start
  end

  test "an attempt that answered without a body hands its status to the next" do
    first = attempt
    first.start
    first.run { answer(status: 204) }

    assert_equal answer(status: 204), attempt.start
  end

  test "an attempt whose answer can't be shown again refuses the next, and doesn't run it" do
    first = attempt
    first.start
    first.run { answer(status: 201, replayable: false) }

    assert_raises(IdempotentRequest::Unreplayable) { attempt.start }
  end

  test "an action that refuses the request lets its key go" do
    first = attempt
    first.start
    first.run { answer(status: 422) }

    assert_nil attempt.start
  end

  test "an action that refuses the request after a write committed leaves the outcome unknown" do
    first = attempt
    first.start

    assert_difference -> { Comment.count }, +1 do
      first.run { @recording.comments.create! body: "Committed", creator: users(:kevin); answer(status: 422) }
      assert_raises(IdempotentRequest::OutcomeUnknown) { attempt.start }
    end
  end

  test "an action that refuses the request after its recorded writes committed leaves the outcome unknown" do
    first = attempt
    first.start
    first.run { first.record { @recording.comments.create! body: "Committed", creator: users(:kevin) }; answer(status: 409) }

    assert_raises(IdempotentRequest::OutcomeUnknown) { attempt.start }
  end

  test "an action that refuses the request after its writes rolled back lets its key go" do
    first = attempt
    first.start

    assert_no_difference -> { Comment.count } do
      first.run do
        ApplicationRecord.transaction do
          @recording.comments.create! body: "Rolled back", creator: users(:kevin)
          raise ActiveRecord::Rollback
        end
        answer(status: 422)
      end
    end

    assert_nil attempt.start
  end

  test "an action that fails outside its recorded writes leaves the outcome unknown, for good" do
    first = attempt
    first.start
    assert_raises(ActiveRecord::LockWaitTimeout) { first.run { raise ActiveRecord::LockWaitTimeout } }

    assert_raises(IdempotentRequest::OutcomeUnknown) { attempt.start }
  end

  test "an action that fails after its recorded writes committed leaves the outcome unknown" do
    first = attempt
    first.start
    assert_raises(ActiveRecord::LockWaitTimeout) do
      first.run { first.record { @recording }; raise ActiveRecord::LockWaitTimeout }
    end

    assert_raises(IdempotentRequest::OutcomeUnknown) { attempt.start }
  end

  test "an action answering 5xx leaves the outcome unknown" do
    first = attempt
    first.start
    first.run { answer(status: 500) }

    assert_raises(IdempotentRequest::OutcomeUnknown) { attempt.start }
  end

  test "an attempt whose writes fail before committing lets its key go" do
    first = attempt
    first.start

    assert_no_difference -> { Comment.count } do
      assert_raises(ActiveRecord::RecordInvalid) do
        first.run do
          first.record do
            @recording.comments.create! body: "Rolled back"
            raise ActiveRecord::RecordInvalid
          end
        end
      end
    end

    assert_nil attempt.start
  end

  test "an attempt that never reaches its writes lets its key go when it settles" do
    first = attempt
    first.start
    first.settle

    assert_nil attempt.start
  end

  test "an attempt that recorded keeps its key when it settles" do
    first = attempt
    first.start
    first.run { first.record { @recording }; created }
    first.settle

    assert_equal created, attempt.start
  end

  test "a key dated ahead of the server's clock keeps its marker for as long as the key is taken" do
    key = uuid_v7(at: 4.minutes.from_now)

    attempt(key: key).then { finish it }
    travel IdempotentRequest.window + 3.minutes

    assert_equal created, attempt(key: key).start
  end

  test "a key stamped too far ahead to date keeps its marker until it is dated and past the window" do
    key = uuid_v7(at: 10.minutes.from_now)

    attempt(key: key).then { finish it }
    travel IdempotentRequest.window + 9.minutes
    assert_equal created, attempt(key: key).start

    travel 2.minutes
    assert_raises(IdempotentRequest::Expired) { attempt(key: key).start }
  end

  test "a key dated up to the window ahead is taken, and one dated further ahead is refused before it runs" do
    freeze_time

    assert_nil attempt(key: uuid_v7(at: IdempotentRequest.window.from_now)).start
    error = assert_raises(IdempotentRequest::Key::Invalid) { attempt(key: uuid_v7(at: IdempotentRequest.window.from_now + 1.second)).start }
    assert_equal "This key is dated more than #{IdempotentRequest.window.inspect} ahead. Check the clock that minted it.", error.message
  end

  test "a marker past its lifetime is forgotten, and the key's next attempt runs" do
    attempt.then { finish it }
    travel IdempotentRequest.window + IdempotentRequest::Key::FUTURE_SKEW + 1.second

    assert_nil attempt.start
  end

  test "each part of the scope keeps its own markers" do
    attempt(scope: [ 1, 2, "session" ]).then { finish it }

    [ [ 9, 2, "session" ], [ 1, 9, "session" ], [ 1, 2, "app/9" ] ].each do |scope|
      assert_nil attempt(scope: scope).start, "#{scope} shared the marker"
    end
    assert_nil attempt(scope: [ 1, 2, "session" ], action: "cards/comments#create").start
    assert_equal created, attempt(scope: [ 1, 2, "session" ]).start
  end

  test "a different request under the same key is refused" do
    attempt.then { finish it }

    assert_raises(IdempotentRequest::KeyReused) { attempt(request_digest: IdempotentRequest.digest([ "other" ])).start }
  end

  test "a different request under the same key is refused when only the formats, media type or unparsed body differ" do
    attempt(request_digest: "new", legacy_request_digest: "legacy").then { finish it }

    assert_raises(IdempotentRequest::KeyReused) { attempt(request_digest: "other", legacy_request_digest: "legacy").start }
    assert_equal created, attempt(request_digest: "new", legacy_request_digest: "legacy").start
  end

  test "a marker from before the digest counted formats, media type and unparsed body answers a resend by its legacy digest" do
    old = attempt(request_digest: "legacy")
    old.start
    old.run { old.record { @recording }; created }
    IdempotentRequest.store.replace marker_key(old), stored_marker(old).except("request_digest"), owner: stored_marker(old)["owner"], expires_in: 1.hour

    assert_equal created, attempt(request_digest: "new", legacy_request_digest: "legacy").start
    assert_raises(IdempotentRequest::KeyReused) { attempt(request_digest: "new", legacy_request_digest: "other").start }
  end

  test "a marker keeps the legacy digest where a server still running the old code reads it" do
    first = attempt(request_digest: "new", legacy_request_digest: "legacy")
    finish first

    assert_equal "legacy", stored_marker(first)["digest"]
    assert_equal "new", stored_marker(first)["request_digest"]
  end

  test "a marker the store lost between a refused claim and its read is unavailable, not a run" do
    IdempotentRequest.store.stubs(:claim).returns(false)
    IdempotentRequest.store.stubs(:read).returns(nil)

    assert_raises(IdempotentRequest::Unavailable) { attempt.start }
  end

  test "the store failing after the writes commit leaves the request's own outcome standing" do
    first = attempt
    first.start
    IdempotentRequest.store.stubs(:replace).raises(IdempotentRequest::Unavailable)

    assert_equal created, first.run { first.record { @recording }; created }
  end

  test "request digests ignore hash order and keep array order" do
    assert_equal IdempotentRequest.digest({ a: 1, b: [ 1, 2 ] }), IdempotentRequest.digest({ "b" => [ 1, 2 ], "a" => 1 })
    assert_not_equal IdempotentRequest.digest({ b: [ 1, 2 ] }), IdempotentRequest.digest({ b: [ 2, 1 ] })
  end


  test "advertising without honored_since fails at boot" do
    raw = { window: 3600, advertise: true, honored_since: nil, disabled: [] }

    assert_raises(ArgumentError) { IdempotencyKeysHonored.settings(raw) }
    assert IdempotencyKeysHonored.settings(raw.merge(honored_since: "2027-01-05T17:00:00Z"))[:advertise]
  end

  private
    def finish(attempt)
      attempt.start
      attempt.run { attempt.record { @recording }; created }
    end

    def created
      answer(status: 201, record_id: @recording.id)
    end

    def answer(status:, location: nil, record_id: nil, replayable: true)
      IdempotentRequest::Answer.new(status:, location:, record_id:, replayable:)
    end

    def attempt(key: "k-1", action: "cards#create", scope: [ 1, 2, "session" ], request_digest: IdempotentRequest.digest([ "same" ]), legacy_request_digest: nil)
      IdempotentRequest.new key: IdempotentRequest::Key.new(key), action: action, scope: scope, request_digest: request_digest, legacy_request_digest: legacy_request_digest
    end

    def marker_key(attempt)
      attempt.instance_variable_get(:@marker_key)
    end

    def stored_marker(attempt)
      IdempotentRequest.store.read(marker_key(attempt))
    end
end
