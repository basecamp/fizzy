module Deployment
  module FreshAfter
    # Whether the replica connection a read will use has applied a position: true when fresh.
    #
    # First a free GTID_SUBSET against what the replica has executed. Then, if it is behind and a waiter slot is
    # free, WAIT_FOR_EXECUTED_GTID_SET for at most the budget, timed from this read rather than from the write,
    # so a read arriving late in a lag spell still gets its chance. Over the waiter cap a read gets only the free
    # check. Errors propagate: the caller answers unknown, not fresh.
    class ReplicaCheck
      # A timeout of 0 makes WAIT_FOR_EXECUTED_GTID_SET wait forever, so never pass one.
      MINIMUM_WAIT = 0.001

      # Backstop past the wait's own timeout, in case the server overruns it.
      EXECUTION_TIME_MARGIN = 50 # milliseconds

      attr_reader :connection, :position, :budget

      def initialize(connection, position, budget:)
        @connection, @position, @budget = connection, position, budget
      end

      def fresh?
        applied? || waited?
      end

      private
        def applied?
          connection.select_value(ApplicationRecord.sanitize_sql_array([ "SELECT GTID_SUBSET(?, #{FreshAfter.executed_gtid_set})", position ])) == 1
        end

        def waited?
          WaiterSlots.claim do |claimed|
            if claimed
              wait
            else
              FreshAfter.instrument :waiter_overflow
              false
            end
          end
        end

        def wait
          started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

          wait_for_executed_gtid_set.tap do |fresh|
            FreshAfter.instrument :replica_wait, fresh: fresh, duration: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
          end
        end

        # 0 when applied, 1 on timeout, NULL on a bad argument: only 0 is fresh.
        def wait_for_executed_gtid_set
          timeout = [ budget.to_f, MINIMUM_WAIT ].max
          hint = "/*+ MAX_EXECUTION_TIME(#{(timeout * 1000).ceil + EXECUTION_TIME_MARGIN}) */"

          connection.select_value(ApplicationRecord.sanitize_sql_array([ "SELECT #{hint} WAIT_FOR_EXECUTED_GTID_SET(?, #{format("%.3f", timeout)})", position ])) == 0
        end
    end
  end
end
