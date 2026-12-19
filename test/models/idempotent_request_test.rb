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
    first.record { @recording }

    assert_equal @recording.id, attempt.start
  end

  test "an attempt whose writes fail before committing lets its key go" do
    first = attempt
    first.start

    assert_no_difference -> { Comment.count } do
      assert_raises(ActiveRecord::RecordInvalid) do
        first.record do
          @recording.comments.create! body: "Rolled back"
          raise ActiveRecord::RecordInvalid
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
    first.record { @recording }
    first.settle

    assert_equal @recording.id, attempt.start
  end

  test "a key dated ahead of the server's clock keeps its marker for as long as the key is taken" do
    key = uuid_v7(at: 4.minutes.from_now)

    attempt(key: key).then { it.start; it.record { @recording } }
    travel IdempotentRequest.window + 3.minutes

    assert_equal @recording.id, attempt(key: key).start
  end

  test "a key stamped too far ahead to date keeps its marker until it is dated and past the window" do
    key = uuid_v7(at: 10.minutes.from_now)

    attempt(key: key).then { it.start; it.record { @recording } }
    travel IdempotentRequest.window + 9.minutes
    assert_equal @recording.id, attempt(key: key).start

    travel 2.minutes
    assert_raises(IdempotentRequest::Expired) { attempt(key: key).start }
  end

  test "a marker past its lifetime is forgotten, and the key's next attempt runs" do
    attempt.then { it.start; it.record { @recording } }
    travel IdempotentRequest.window + IdempotentRequest::Key::FUTURE_SKEW + 1.second

    assert_nil attempt.start
  end

  test "each part of the scope keeps its own markers" do
    attempt(scope: [ 1, 2, "session" ]).then { it.start; it.record { @recording } }

    [ [ 9, 2, "session" ], [ 1, 9, "session" ], [ 1, 2, "app/9" ] ].each do |scope|
      assert_nil attempt(scope: scope).start, "#{scope} shared the marker"
    end
    assert_nil attempt(scope: [ 1, 2, "session" ], action: "cards/comments#create").start
    assert_equal @recording.id, attempt(scope: [ 1, 2, "session" ]).start
  end

  test "a different request under the same key is refused" do
    attempt.then { it.start; it.record { @recording } }

    assert_raises(IdempotentRequest::KeyReused) { attempt(request_digest: IdempotentRequest.digest([ "other" ])).start }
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

    assert_equal @recording, first.record { @recording }
  end

  test "request digests ignore hash order and keep array order" do
    assert_equal IdempotentRequest.digest({ a: 1, b: [ 1, 2 ] }), IdempotentRequest.digest({ "b" => [ 1, 2 ], "a" => 1 })
    assert_not_equal IdempotentRequest.digest({ b: [ 1, 2 ] }), IdempotentRequest.digest({ b: [ 2, 1 ] })
  end

  private
    def attempt(key: "k-1", action: "cards#create", scope: [ 1, 2, "session" ], request_digest: IdempotentRequest.digest([ "same" ]))
      IdempotentRequest.new key: IdempotentRequest::Key.new(key), action: action, scope: scope, request_digest: request_digest
    end
end
