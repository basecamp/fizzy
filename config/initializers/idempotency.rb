# Parsed once at boot, so a malformed window or cutoff fails the deploy, not a request.
Rails.application.configure do
  settings = config_for(:idempotency)

  config.x.idempotency.window = Integer(settings.fetch(:window)).seconds
  config.x.idempotency.actions = settings.fetch(:actions).to_h do |action, options|
    [ action.to_s, { advertise: options[:advertise] == true, honored_since: options[:honored_since]&.then { Time.iso8601(it.to_s) } } ]
  end
end
