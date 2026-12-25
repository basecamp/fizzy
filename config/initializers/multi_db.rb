require "deployment"
require_relative "extensions"

if ActiveRecord::Base.replica_configured?
  Rails.application.configure do
    config.active_record.database_selector = { delay: 0.seconds }
    config.active_record.database_resolver = Deployment::DatabaseResolver
    config.active_record.database_resolver_context = Deployment::FreshAfter::Context

    # Marks tokened reads fresh or stale, and keeps a stale one out of caches. It must sit outside Rack::ETag and
    # inside Rack::ConditionalGet; see Deployment::FreshAfter::Answer.
    config.middleware.insert_before Rack::ETag, Deployment::FreshAfter::Answer
  end

  ActiveSupport.on_load(:active_record) do
    ActiveRecord::ConnectionAdapters::AbstractAdapter.prepend Deployment::FreshAfter::SynchronousQueries
  end
end
