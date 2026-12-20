# Says on every response that this origin honors Idempotency-Key, while advertising is on. A client
# learns support per origin from any response, and takes a 2xx without the header as support
# withdrawn, so it goes on all of them: engines', errors' and direct uploads' included.
class IdempotencyKeysHonored
  HEADER = "idempotency-key-honored"

  # Parsed once at boot, so a malformed window or cutoff fails the deploy, not a request.
  def self.settings(raw)
    {
      window: Integer(raw.fetch(:window)).seconds,
      advertise: raw.fetch(:advertise) == true,
      honored_since: raw[:honored_since]&.then { Time.iso8601(it.to_s) },
      disabled: Array(raw.fetch(:disabled)).map(&:to_s).to_set
    }.tap do |settings|
      if settings[:advertise] && settings[:honored_since].nil?
        raise ArgumentError, "config/idempotency.yml: set honored_since before turning advertise on"
      end
    end
  end

  def initialize(app)
    @app = app
  end

  def call(env)
    @app.call(env).tap do |_status, headers, _body|
      headers[HEADER] = "?1" if Rails.configuration.x.idempotency.advertise
    end
  end
end

Rails.application.configure do
  IdempotencyKeysHonored.settings(config_for(:idempotency)).each do |name, value|
    config.x.idempotency.public_send("#{name}=", value)
  end

  config.middleware.insert_before 0, IdempotencyKeysHonored
end
