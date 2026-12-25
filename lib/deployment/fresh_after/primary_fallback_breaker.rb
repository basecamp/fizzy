module Deployment
  module FreshAfter
    # Bounds how many tokened reads one worker sends to the primary when its replica lags.
    #
    # In the primary datacenter a read the replica can't confirm falls back to the primary. During a long spell
    # that would move every tokened read there, the cascade fizzy#1656's review warned of. Past LIMIT fallbacks
    # in a WINDOW, a worker serves the replica and answers stale until the window turns.
    module PrimaryFallbackBreaker
      WINDOW = 10.seconds
      LIMIT = Integer(ENV.fetch("FRESH_AFTER_PRIMARY_FALLBACKS_PER_WINDOW", 20))

      class << self
        def allow?(now: Process.clock_gettime(Process::CLOCK_MONOTONIC))
          if @window_started_at.nil? || now - @window_started_at >= WINDOW
            @window_started_at, @fallbacks = now, 0
          end

          if @fallbacks < LIMIT
            @fallbacks += 1
            true
          else
            FreshAfter.instrument :breaker_trip
            false
          end
        end

        def reset
          @window_started_at = @fallbacks = nil
        end
      end
    end
  end
end
