# One attempt at an API create a client may send again under the same Idempotency-Key
# (IdempotencyKeys, docs/api/README.md "Retrying creates safely"). A marker in a short-lived store,
# scoped to the account, the identity, the app or token they came through, the action and the key,
# tells a resend what became of the first attempt:
#
# - in progress: the first attempt claimed the key and may still be running. A resend gets 409 to
#   send again later, until the attempt is older than any request can run (IN_FLIGHT_LIMIT); then
#   its outcome is unknown, for good.
# - done: the first attempt's action answered with success. A resend is answered again from what it
#   left: the record it made, shown as it is now; or, for an action that answered without a body,
#   the same status. An answer with a body that can't be shown again (a secret shown once) is
#   refused as unreplayable.
# - unknown: the first attempt's action may have written something and then failed. A resend never
#   runs.
#
# Reaching the action is the line. An attempt refused before it (an access check or a precondition
# halting) lets its key go, as does an action that answers 4xx having committed no write: it refused
# the request and made nothing. One that answers 4xx after a write committed made something a resend
# would make again, so its outcome is unknown. Past the line, a failure is unknown too, unless the
# action's writes ran in +record+, whose transaction rolled them back before they finished: then
# nothing was made, and the key goes.
#
# A marker lives for the window W (config/idempotency.yml), plus however far ahead its key is dated,
# and is then forgotten. Forgetting is safe because a UUIDv7 key carries its own age: one older than
# W is refused before anything runs, so a key the store no longer holds can never create again. One
# dated more than W ahead is refused too, before it runs. Any other key gets W and no more.
#
# The store failing never lets a request run unguarded: claiming a key raises Unavailable, and the
# request is refused.
class IdempotentRequest
  # The longest an attempt can still be running: six times kamal-proxy's 30-second response_timeout,
  # which Fizzy's proxy keeps, for a request the proxy gave up on that runs on behind it.
  IN_FLIGHT_LIMIT = 180.seconds

  class Expired < StandardError; end
  class KeyReused < StandardError; end
  class InProgress < StandardError; end
  class OutcomeUnknown < StandardError; end
  class Unavailable < StandardError; end
  class Unreplayable < StandardError; end

  # How a done attempt's action answered, which is what its resend is answered with.
  Answer = Data.define(:status, :location, :record_id, :replayable)

  attr_reader :key, :action

  class << self
    # Whether every response says the origin honors keys. A client takes Idempotency-Key-Honored as
    # true of the whole origin, so it is one switch, and while it is on, an action that doesn't honor
    # keys refuses a keyed create rather than run it unguarded.
    def advertising?
      Rails.configuration.x.idempotency.advertise
    end

    # Whether a client is told the action honors keys: while advertising, every action that does.
    def advertised?(action)
      advertising? && honors?(action)
    end

    # Every action honors keys unless its kill switch is on (config/idempotency.yml disabled).
    def honors?(action)
      !Rails.configuration.x.idempotency.disabled.include?(action)
    end

    def honored_since
      Rails.configuration.x.idempotency.honored_since
    end

    def window
      Rails.configuration.x.idempotency.window
    end

    # Solid Cache's table where the app caches in Solid Cache (production, self-hosted included);
    # otherwise, as in development, a cache in this process.
    def store
      Rails.configuration.x.idempotency.marker_store ||= \
        if Rails.cache.is_a?(SolidCache::Store)
          IdempotentRequest::EntryStore.new
        else
          IdempotentRequest::CacheStore.new(ActiveSupport::Cache::MemoryStore.new)
        end
    end

    # A digest of a request, its values in a canonical order so the same request always gets the
    # same one.
    def digest(value)
      Digest::SHA256.hexdigest JSON.generate(canonical(value))
    end

    private
      def canonical(value)
        case value
        when Hash then value.to_h { |name, entry| [ name.to_s, canonical(entry) ] }.sort.to_h
        when Array then value.map { canonical(it) }
        else value
        end
      end
  end

  # +legacy_request_digest+ is the request's digest as markers written before it counted the formats,
  # media type and unparsed body had it (IdempotencyKeys#idempotent_request_digests).
  def initialize(key:, action:, scope:, request_digest:, legacy_request_digest: nil)
    @key, @action, @request_digest, @legacy_request_digest = key, action, request_digest, legacy_request_digest
    @marker_key = "idempotency/#{Digest::SHA256.hexdigest(JSON.generate([ action, *scope, key.value ]))}"
    @owner, @started_at = SecureRandom.uuid, Time.current
    @expires_at = marker_expiry
  end

  # Claims the key for this attempt and returns nil, so the request goes on; or returns the Answer
  # an earlier attempt left, to answer with again. Raises when the request mustn't run.
  def start
    refuse_expired_key
    refuse_key_dated_too_far_ahead

    if store.claim(@marker_key, marker(:in_progress), expires_in: remaining)
      @state = :claimed
      refuse_key_from_before_adoption
      count :ran
      nil
    else
      previous_answer.tap { count :replayed }
    end
  rescue Unavailable
    count :unavailable
    raise
  end

  # Runs the action, which returns the Answer it gave, and marks the key by it: done for success,
  # let go for a refusal (4xx) that committed no write, unknown otherwise. An action that raises
  # leaves the key unknown, unless its writes ran in +record+ and were rolled back before they
  # finished.
  def run
    @state = :running
    noting_commits { yield }.tap { answered it }
  rescue StandardError
    @state == :rolled_back ? abandon : interrupted
    raise
  end

  # Runs the action's writes in one transaction and returns what they return. If they fail before
  # they finish, nothing committed, and the key is let go for a resend to run. If they finish and the
  # commit then fails, or the action fails after them, the outcome is unknown.
  def record
    @state = :recording
    finished = false

    ApplicationRecord.transaction { yield.tap { finished = true } }.tap { @state = :running }
  rescue StandardError
    @state = finished ? :running : :rolled_back
    raise
  end

  # Lets the key go if the action was never reached: an access check or a precondition refused the
  # request, so a resend may run.
  def settle
    abandon if @state == :claimed
  end

  private
    delegate :store, :window, to: :class

    # Outlives every attempt the key can still be taken for. A dated key is taken until W past its
    # stamp, which may be up to Key::FUTURE_SKEW ahead of now, or further, up to W, for a key stamped
    # ahead of that: undated now, it is dated, and taken, until W past its stamp. An undated key gets W.
    def marker_expiry
      [ @started_at + window + Key::FUTURE_SKEW, (key.stamped_at + window if key.stamped_at) ].compact.max
    end

    def refuse_expired_key
      if key.minted_at&.before?(window.ago)
        count :expired
        raise Expired, "This key was minted more than #{window.inspect} ago"
      end
    end

    # A key's stamp decides how long its marker must last (+marker_expiry+). One stamped more than W
    # ahead came from a clock too wrong to keep a marker for, and is refused before it runs.
    def refuse_key_dated_too_far_ahead
      if key.stamped_at&.after?(window.from_now)
        raise Key::Invalid, "This key is dated more than #{window.inspect} ahead. Check the clock that minted it."
      end
    end

    def refuse_key_from_before_adoption
      if key.minted_at && (since = self.class.honored_since) && key.minted_at.before?(since)
        abandon
        count :expired
        raise Expired, "This key was minted before this server honored keys"
      end
    end

    def previous_answer
      if previous = store.read(@marker_key)
        outcome_of previous
      else
        raise Unavailable, "The key's marker could neither be claimed nor read"
      end
    end

    def outcome_of(previous)
      case
      when !same_request?(previous)
        count :reused
        raise KeyReused, "This key was sent before with a different request"
      when previous["state"] == "done" && previous["replayable"]
        Answer.new(**previous.slice("status", "location", "record_id", "replayable").symbolize_keys)
      when previous["state"] == "done"
        count :unreplayable
        raise Unreplayable, "An earlier attempt with this key succeeded, and its answer can't be shown again"
      when previous["state"] == "in_progress" && Time.at(previous.fetch("started_at")).after?(IN_FLIGHT_LIMIT.ago)
        count :in_progress
        raise InProgress, "An earlier attempt with this key is still running"
      else
        count :unknown
        raise OutcomeUnknown, "An earlier attempt with this key ended without a known outcome"
      end
    end

    # A marker from before the digest counted formats, media type and unparsed body has only the
    # legacy digest, so an honest resend across the deploy still matches it. Remove this, and the
    # legacy digest the marker keeps for servers still running the old code, once those markers are
    # gone and rolling back past this change is off the table: a day and W after it deployed, the
    # longest an old marker could live.
    def same_request?(previous)
      if previous.key?("request_digest")
        previous["request_digest"] == @request_digest
      else
        previous["digest"] == (@legacy_request_digest || @request_digest)
      end
    end

    # Notes whether a write the action made committed: one outside a transaction commits as it runs,
    # one inside a transaction commits with it, and one a rollback undid never did. Only this request's
    # own writes count; the subscription sees every thread's. The marker's own writes come before and
    # after, not during.
    def noting_commits(&action)
      context = ActiveSupport::IsolatedExecutionState.context
      noting = ->(*, payload) { note_commit(payload) if ActiveSupport::IsolatedExecutionState.context.equal?(context) }

      ActiveSupport::Notifications.subscribed(noting, "sql.active_record", &action)
    end

    def note_commit(payload)
      if !payload[:cached] && !payload[:exception] && payload[:connection]&.write_query?(payload[:sql])
        transaction = payload[:connection].current_transaction

        if transaction.joinable?
          transaction.after_commit { @committed = true }
        else
          @committed = true
        end
      end
    end

    def answered(answer)
      case answer.status
      when 200...400 then complete(answer)
      when 400...500 then @committed ? interrupted : abandon
      else interrupted
      end
    end

    def complete(answer)
      settle_marker { store.replace(@marker_key, marker(:done, **answer.to_h), owner: @owner, expires_in: remaining) }
    end

    def interrupted
      settle_marker { store.replace(@marker_key, marker(:unknown), owner: @owner, expires_in: remaining) }
    end

    def abandon
      settle_marker { store.release(@marker_key, owner: @owner) }
    end

    # Once per attempt. The request's own outcome stands when the store fails here. A marker left in
    # progress answers 409 for IN_FLIGHT_LIMIT, then "outcome unknown": never a second run.
    def settle_marker
      unless @state == :settled
        @state = :settled
        yield
      end
    rescue Unavailable => error
      count :unsettled
      Rails.error.report error, handled: true, severity: :warning
    end

    def marker(state, **details)
      { "state" => state.to_s, "owner" => @owner, "request_digest" => @request_digest, "digest" => @legacy_request_digest || @request_digest,
        "started_at" => @started_at.to_f, **details.stringify_keys }
    end

    def remaining
      [ @expires_at - Time.current, 1.second ].max
    end

    def count(outcome)
      ActiveSupport::Notifications.instrument "outcome.idempotent_request", action: action, outcome: outcome
    end
end
