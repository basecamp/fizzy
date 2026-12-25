# Idempotency markers in a cache in this process, where the app doesn't cache in Solid Cache: development,
# whose server runs one process. Markers dedupe only within it, and are lost when it restarts.
#
# Replacing and releasing check the owner, then write: two steps, not one. Only an attempt that
# outlived the window could lose a race there.
class IdempotentRequest::CacheStore
  attr_reader :cache

  def initialize(cache)
    @cache = cache
  end

  def claim(key, marker, expires_in:)
    cache.write(key, marker, expires_in: expires_in, unless_exist: true)
  end

  def read(key)
    cache.read(key)
  end

  def replace(key, marker, owner:, expires_in:)
    if owned?(key, owner)
      cache.write(key, marker, expires_in: expires_in) or raise IdempotentRequest::Unavailable, "The cache refused the marker"
    end
  end

  def release(key, owner:)
    cache.delete(key) if owned?(key, owner)
  end

  def clear
    cache.clear
  end

  private
    def owned?(key, owner)
      read(key)&.fetch("owner") == owner
    end
end
