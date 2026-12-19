# The Idempotency-Key a client sent: a structured-field string (RFC 9651 §3.3.3), as
# draft-ietf-httpapi-idempotency-key-header asks, or, leniently, the same characters bare, as most
# clients send a UUID. The quoted form, unescaped, is the same key as the bare one.
#
# A UUIDv7 key is dated: it carries the time it was minted, which is what lets a server forget it
# safely (IdempotentRequest). Any other key is honored too, for the window only.
class IdempotentRequest::Key
  QUOTED = /\A"((?:[\x20\x21\x23-\x5B\x5D-\x7E]|\\["\\])*)"\z/
  BARE = /\A[\x21\x23-\x5B\x5D-\x7E]+\z/
  LENGTH = 1..255

  UUID_V7 = /\A\h{8}-\h{4}-7\h{3}-[89ab]\h{3}-\h{12}\z/i

  # A key dated further ahead than this came from a clock too wrong to trust, so it counts as undated.
  FUTURE_SKEW = 5.minutes

  # A key stamped further ahead than this is refused. Its marker would have to outlast the stamp's window,
  # and Solid Cache forgets rows after max_age (config/cache.yml); a key it forgot while the key was
  # still undated would run again.
  FUTURE_LIMIT = 1.day

  class Invalid < StandardError; end

  attr_reader :value

  def self.parse(header)
    value = header.match(QUOTED)&.then { it[1].gsub(/\\(["\\])/, '\1') } || header[BARE]

    if !value&.length.in?(LENGTH)
      raise Invalid, "Idempotency-Key must be a string of 1 to 255 printable ASCII characters"
    elsif (key = new(value)).stamped_at&.after?(FUTURE_LIMIT.from_now)
      raise Invalid, "Idempotency-Key is a UUIDv7 stamped more than a day ahead; check the clock that minted it"
    else
      key
    end
  end

  def initialize(value)
    @value = value
  end

  # When the key was minted, by its UUIDv7 stamp; nil for a key with no stamp, or one stamped too far
  # ahead to trust.
  def minted_at
    stamped_at&.then { it unless it > FUTURE_SKEW.from_now }
  end

  # The time a UUIDv7 key is stamped with, however far ahead. A key stamped ahead is undated now, but
  # dated once the clock passes its stamp, so its marker has to last until the stamp's window ends.
  def stamped_at
    if value.match?(UUID_V7)
      Time.at(Rational(value.delete("-").first(12).to_i(16), 1000))
    end
  end
end
