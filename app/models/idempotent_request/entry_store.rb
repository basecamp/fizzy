# Idempotency markers as rows of Solid Cache's table, written directly rather than through Rails.cache.
#
# Rails.cache can't hold them safely. Its failsafe swallows a timeout, deadlock or lost connection and
# answers as if nothing failed, so a claim could fail open. And an unless_exist write reads, then
# upserts: under READ COMMITTED, which Fizzy's MySQL runs, two attempts can both find no marker and
# both write, and both run. Here a claim is one INSERT against the table's unique key_hash index, which
# exactly one attempt wins whatever the isolation level; replacing or releasing a marker is one UPDATE
# or DELETE conditioned on the marker the owner last read, so it never overwrites another attempt's.
# Any database error raises IdempotentRequest::Unavailable, and the request is refused.
#
# A row carries its own expiry in its marker, since the table has none of its own: an expired marker
# reads as absent, and a claim takes it over by deleting the row it read and inserting its own. Solid
# Cache deletes rows itself once they pass its max_age (config/cache.yml), which must stay longer than
# any marker's lifetime.
#
# Keys are namespaced like the app's cache keys, so environments sharing a cache database stay apart.
# Each datacenter has its own cache database; this works because every POST is served in the primary
# datacenter (kamal-proxy sends writes to its writer targets there).
class IdempotentRequest::EntryStore
  def claim(key, marker, expires_in:)
    connected do
      insert(key, encode(marker, expires_in)) || take_over_expired(key, encode(marker, expires_in))
    end
  end

  def read(key)
    connected { live_marker(row(key)) }
  end

  def replace(key, marker, owner:, expires_in:)
    connected do
      if (current = row(key)) && live_marker(current)&.fetch("owner") == owner
        swap(key, current, encode(marker, expires_in))
      end
    end
  end

  def release(key, owner:)
    connected do
      if (current = row(key)) && live_marker(current)&.fetch("owner") == owner
        entries(key).where(value: current).delete_all
      end
    end
  end

  def clear
    connected { SolidCache::Entry.where(SolidCache::Entry.arel_table[:key].matches("#{namespaced("")}%")).delete_all }
  end

  private
    # Rails.cache's namespace (config/cache.yml), or the environment's name where the app doesn't cache
    # in Solid Cache.
    def namespace
      Rails.cache.options[:namespace] || Rails.env
    end

    def namespaced(key)
      "#{namespace}:#{key}"
    end

    def insert(key, value)
      row = { key: namespaced(key), key_hash: key_hash(key), value: value, byte_size: byte_size(key, value) }
      SolidCache::Entry.insert!(row, record_timestamps: true)
      true
    rescue ActiveRecord::RecordNotUnique
      false
    end

    # Deletes the expired row and claims afresh, rather than updating it in place, so the new marker's
    # row is as young as its marker: Solid Cache ages rows out by when they were made, and a renewed
    # marker in an old row could go before its window ends. Of attempts racing here, one inserts.
    def take_over_expired(key, value)
      if (current = row(key)) && live_marker(current).nil?
        entries(key).where(value: current).delete_all
        insert(key, value)
      else
        false
      end
    end

    def swap(key, current, value)
      entries(key).where(value: current).update_all(value: value, byte_size: byte_size(key, value)) == 1
    end

    def row(key)
      entries(key).pick(:value)
    end

    def entries(key)
      SolidCache::Entry.where(key_hash: key_hash(key), key: namespaced(key))
    end

    def live_marker(value)
      if value
        JSON.parse(value).then { it.except("expires_at") if it["expires_at"] > Time.current.to_f }
      end
    end

    def encode(marker, expires_in)
      JSON.generate(marker.merge("expires_at" => (Time.current + expires_in).to_f))
    end

    # As Solid Cache derives them, so its expiry and size estimates count these rows like its own.
    def key_hash(key)
      Digest::SHA256.digest(namespaced(key)).unpack1("q>")
    end

    def byte_size(key, value)
      namespaced(key).bytesize + value.bytesize + SolidCache::Entry::ESTIMATED_ROW_OVERHEAD
    end

    # Encrypted values are written fresh each time, so a marker could never be matched to replace it.
    def connected(&block)
      if SolidCache.configuration.encrypt?
        raise IdempotentRequest::Unavailable, "Idempotency markers can't be kept in an encrypted Solid Cache"
      else
        SolidCache::Record.with_shard(SolidCache.configuration.shard_keys.first) do
          SolidCache::Entry.uncached(&block)
        end
      end
    rescue ActiveRecord::ActiveRecordError, JSON::ParserError => error
      raise IdempotentRequest::Unavailable, "Solid Cache failed: #{error.class}"
    end
end
