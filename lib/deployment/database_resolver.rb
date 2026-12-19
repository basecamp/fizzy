module Deployment
  class DatabaseResolver < ActiveRecord::Middleware::DatabaseSelector::Resolver
    # How long a read with a Fresh-After token may wait for its replica. The primary datacenter falls back to its
    # primary, so it waits less; elsewhere the replica is all there is. No read crosses to another datacenter.
    PRIMARY_DATACENTER_BUDGET = 0.05
    SECONDARY_DATACENTER_BUDGET = 0.25

    def self.in_primary_datacenter?
      ENV["PRIMARY_DATACENTER"].present? || Rails.env.local?
    end

    def reading_request?(request)
      # Disables writes (and so primary-DB stickiness) in non-primary datacenters
      super || !DatabaseResolver.in_primary_datacenter?
    end

    def read(&blk)
      if context.fresh_after_position
        FreshAfter.synchronously { read_after_own_writes(&blk) }
      else
        super
      end
    end

    private
      def read_from_primary?
        # Only the primary datacenter can read from the primary database, non-primary DCs have local DB replicas
        super && DatabaseResolver.in_primary_datacenter?
      end

      # A read that echoes its client's Fresh-After token. The replica connection that answers is the one checked:
      # it stays leased to this request, and the context drops the claim if it reconnected meanwhile, perhaps to
      # another host behind the replica's address. Its queries run synchronously (FreshAfter.synchronously), so
      # none takes another pooled connection.
      def read_after_own_writes(&blk)
        case replica_freshness
        when :fresh
          context.answer :fresh, from: :replica
          read_from_replica(&blk)
        when :stale
          if DatabaseResolver.in_primary_datacenter? && FreshAfter::PrimaryFallbackBreaker.allow?
            context.answer :fresh, from: :primary
            read_from_primary(&blk)
          else
            context.answer :stale, from: :replica
            read_from_replica(&blk)
          end
        else
          context.answer :unknown, from: :replica
          read_from_replica(&blk)
        end
      end

      # :fresh, :stale, or nil when the check itself failed: unknown, which claims nothing.
      def replica_freshness
        ActiveRecord::Base.connected_to(role: ActiveRecord.reading_role, prevent_writes: true) do
          connection = ApplicationRecord.lease_connection
          context.checked_replica_connection = context.replica_connection_id(connection)

          FreshAfter::ReplicaCheck.new(connection, context.fresh_after_position, budget: freshness_budget).fresh? ? :fresh : :stale
        end
      rescue => error
        Rails.error.report(error, severity: :warning)
        nil
      end

      def freshness_budget
        DatabaseResolver.in_primary_datacenter? ? PRIMARY_DATACENTER_BUDGET : SECONDARY_DATACENTER_BUDGET
      end
  end
end
