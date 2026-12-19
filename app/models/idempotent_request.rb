# One attempt at an API request a client may send again under the same Idempotency-Key
# (IdempotencyKeys, docs/api/README.md "Retrying creates safely"). A marker in a short-lived store,
# scoped to the account, the user, the app or token they came through, the action and the key, tells
# a resend what became of the first attempt:
#
# - in progress: the first attempt claimed the key and may still be running. A resend gets 409 to
#   send again later, until the attempt is older than any request can run (IN_FLIGHT_LIMIT); then
#   its outcome is unknown, for good.
# - done: the first attempt's writes committed and made a record, which a resend shows again.
# - unknown: the first attempt's writes may have committed and then failed. A resend never runs.
#
# A marker lives for the window W (config/idempotency.yml), plus the skew a dated key may run
# ahead by, and is then forgotten. Forgetting is
# safe because a UUIDv7 key carries its own age: one older than W is refused before anything runs,
# so a key the store no longer holds can never create again. Any other key gets W and no more.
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

  attr_reader :key, :action

  class << self
    def advertised?(action)
      settings_for(action)&.fetch(:advertise) || false
    end

    # Whether any action advertises. A client takes Idempotency-Key-Honored as true of the whole
    # origin, so while one does, the identity endpoint a client probes says so too, and an action
    # that doesn't honor keys refuses a keyed create rather than run it unguarded.
    def advertising?
      Rails.configuration.x.idempotency.actions.any? { |_action, settings| settings[:advertise] }
    end

    def honored_since(action)
      settings_for(action)&.fetch(:honored_since)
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
      def settings_for(action)
        Rails.configuration.x.idempotency.actions[action]
      end

      def canonical(value)
        case value
        when Hash then value.to_h { |name, entry| [ name.to_s, canonical(entry) ] }.sort.to_h
        when Array then value.map { canonical(it) }
        else value
        end
      end
  end

  def initialize(key:, action:, scope:, request_digest:)
    @key, @action, @request_digest = key, action, request_digest
    @marker_key = "idempotency/#{Digest::SHA256.hexdigest(JSON.generate([ action, *scope, key.value ]))}"
    @owner, @started_at = SecureRandom.uuid, Time.current
    @expires_at = marker_expiry
  end

  # Claims the key for this attempt and returns nil, so the action runs; or returns the id of the
  # record an earlier attempt made, to show again. Raises when the request mustn't run.
  def start
    refuse_expired_key

    if store.claim(@marker_key, marker(:in_progress), expires_in: remaining)
      @state = :claimed
      refuse_key_from_before_adoption
      count :ran
      nil
    else
      previous_record_id.tap { count :replayed }
    end
  rescue Unavailable
    count :unavailable
    raise
  end

  # Runs the action's writes in one transaction, which returns the record they made, and marks
  # the key done with it. If they fail, nothing committed and the key is let go for a resend to run,
  # unless they finished and the commit then failed: the outcome is unknown, and the key says so.
  def record
    @state = :recording
    finished = false

    ApplicationRecord.transaction { yield.tap { finished = true } }.tap { complete it }
  rescue StandardError
    finished ? interrupted : abandon
    raise
  end

  # Lets the key go if the action never reached its writes: a precondition refused it, so a resend
  # may run.
  def settle
    abandon if @state == :claimed
  end

  private
    delegate :store, :window, to: :class

    # Outlives every attempt the key can still be taken for. A dated key is taken until W past its
    # stamp, which may be up to Key::FUTURE_SKEW ahead of now, or further for a key stamped ahead of
    # that: undated now, it is dated, and taken, until W past its stamp. An undated key gets W.
    def marker_expiry
      [ @started_at + window + Key::FUTURE_SKEW, (key.stamped_at + window if key.stamped_at) ].compact.max
    end

    def refuse_expired_key
      if key.minted_at&.before?(window.ago)
        count :expired
        raise Expired, "This key was minted more than #{window.inspect} ago"
      end
    end

    def refuse_key_from_before_adoption
      if key.minted_at && (since = self.class.honored_since(action)) && key.minted_at.before?(since)
        abandon
        count :expired
        raise Expired, "This key was minted before #{action} honored keys"
      end
    end

    def previous_record_id
      if previous = store.read(@marker_key)
        outcome_of previous
      else
        raise Unavailable, "The key's marker could neither be claimed nor read"
      end
    end

    def outcome_of(previous)
      case
      when previous["digest"] != @request_digest
        count :reused
        raise KeyReused, "This key was sent before with a different request"
      when previous["state"] == "done"
        previous.fetch("record_id")
      when previous["state"] == "in_progress" && Time.at(previous.fetch("started_at")).after?(IN_FLIGHT_LIMIT.ago)
        count :in_progress
        raise InProgress, "An earlier attempt with this key is still running"
      else
        count :unknown
        raise OutcomeUnknown, "An earlier attempt with this key ended without a known outcome"
      end
    end

    def complete(record)
      settle_marker { store.replace(@marker_key, marker(:done, record_id: record.id), owner: @owner, expires_in: remaining) }
    end

    def interrupted
      settle_marker { store.replace(@marker_key, marker(:unknown), owner: @owner, expires_in: remaining) }
    end

    def abandon
      settle_marker { store.release(@marker_key, owner: @owner) }
    end

    # The request's own outcome stands when the store fails here. A marker left in progress answers
    # 409 for IN_FLIGHT_LIMIT, then "outcome unknown": never a second run.
    def settle_marker
      @state = :settled
      yield
    rescue Unavailable => error
      count :unsettled
      Rails.error.report error, handled: true, severity: :warning
    end

    def marker(state, **details)
      { "state" => state.to_s, "owner" => @owner, "digest" => @request_digest, "started_at" => @started_at.to_f, **details.stringify_keys }
    end

    def remaining
      [ @expires_at - Time.current, 1.second ].max
    end

    def count(outcome)
      ActiveSupport::Notifications.instrument "outcome.idempotent_request", action: action, outcome: outcome
    end
end
