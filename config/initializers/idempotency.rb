# Says on every response that this origin honors Idempotency-Key, while advertising is on. A client
# learns support per origin from any response, and takes a 2xx without the header as support
# withdrawn, so it goes on all of them: engines', errors' and direct uploads' included.
class IdempotencyKeysHonored
  HEADER = "idempotency-key-honored"

  def initialize(app)
    @app = app
  end

  def call(env)
    @app.call(env).tap do |_status, headers, _body|
      headers[HEADER] = "?1" if Rails.configuration.x.idempotency.advertise
    end
  end
end

# Parsed once at boot, so a malformed window or cutoff fails the deploy, not a request.
Rails.application.configure do
  settings = config_for(:idempotency)

  config.x.idempotency.window = Integer(settings.fetch(:window)).seconds
  config.x.idempotency.advertise = settings.fetch(:advertise) == true
  config.x.idempotency.honored_since = settings[:honored_since]&.then { Time.iso8601(it.to_s) }
  config.x.idempotency.disabled = Array(settings.fetch(:disabled)).map(&:to_s).to_set

  if config.x.idempotency.advertise && config.x.idempotency.honored_since.nil?
    raise ArgumentError, "config/idempotency.yml: set honored_since before turning advertise on"
  end

  config.middleware.insert_before 0, IdempotencyKeysHonored
end
