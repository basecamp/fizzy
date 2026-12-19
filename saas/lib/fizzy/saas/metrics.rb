Yabeda.configure do
  SHORT_HISTOGRAM_BUCKETS = [ 0.001, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5 ]

  group :fizzy do
    # Read-your-writes (Deployment::FreshAfter). replica_stale and replica_wait keep the names TransactionPinning
    # gave them: stale answers to tokened reads, and the waits for a lagging replica.
    counter :replica_stale,
      comment: "Number of requests served from a stale replica"

    histogram :replica_wait,
      unit: :seconds,
      comment: "Time spent waiting for replica to catch up with transaction",
      buckets: SHORT_HISTOGRAM_BUCKETS

    counter :fresh_after_minted_total, comment: "Fresh-After tokens minted on write responses, by whether they went in the header or a browser's cookie",
      tags: %i[ carrier ]
    counter :fresh_after_reads_total, comment: "Reads that carried a usable Fresh-After token, by the answer they got (fresh, stale or unknown), where they read, and the token's carrier",
      tags: %i[ freshness source carrier ]
    counter :fresh_after_rejected_total, comment: "Fresh-After tokens ignored, by reason", tags: %i[ reason ]
    counter :fresh_after_waiter_overflows_total, comment: "Tokened reads that found every waiter slot taken"
    counter :fresh_after_breaker_trips_total, comment: "Tokened reads refused a primary fallback by the breaker"
    counter :fresh_after_shared_claims_withheld_total, comment: "Fresh answers sent without their claim because a shared cache may keep the response"

    counter :idempotency_requests_total, comment: "Requests sent with an Idempotency-Key, by what became of them", tags: %i[ action outcome ]
  end
end

ActiveSupport::Notifications.subscribe("minted.fresh_after") { |*, payload| Yabeda.fizzy.fresh_after_minted_total.increment({ carrier: payload[:carrier] }) }
ActiveSupport::Notifications.subscribe("rejected.fresh_after") { |*, payload| Yabeda.fizzy.fresh_after_rejected_total.increment({ reason: payload[:reason] }) }
ActiveSupport::Notifications.subscribe("waiter_overflow.fresh_after") { Yabeda.fizzy.fresh_after_waiter_overflows_total.increment({}) }
ActiveSupport::Notifications.subscribe("breaker_trip.fresh_after") { Yabeda.fizzy.fresh_after_breaker_trips_total.increment({}) }
ActiveSupport::Notifications.subscribe("shared_claim_withheld.fresh_after") { Yabeda.fizzy.fresh_after_shared_claims_withheld_total.increment({}) }
ActiveSupport::Notifications.subscribe("replica_wait.fresh_after") { |*, payload| Yabeda.fizzy.replica_wait.measure({}, payload[:duration]) }

ActiveSupport::Notifications.subscribe("read.fresh_after") do |*, payload|
  Yabeda.fizzy.fresh_after_reads_total.increment({ freshness: payload[:freshness], source: payload[:source], carrier: payload[:carrier] })
  Yabeda.fizzy.replica_stale.increment({}) if payload[:freshness] == :stale
end

# ran, replayed, in_progress, unknown, reused, expired, unsupported, unavailable when the store failed and the
# request was refused, or unsettled when the store failed after the request ran (IdempotentRequest).
ActiveSupport::Notifications.subscribe("outcome.idempotent_request") do |*, payload|
  Yabeda.fizzy.idempotency_requests_total.increment({ action: payload[:action], outcome: payload[:outcome] })
end
