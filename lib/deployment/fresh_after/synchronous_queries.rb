module Deployment
  module FreshAfter
    # Prepended to the adapters: inside FreshAfter.synchronously, load_async and the async_* calculations run
    # inline on the request's own connection, as they already do without an async executor (Fizzy configures
    # none today). Holding this at the adapter covers every async call site, present and future.
    module SynchronousQueries
      def async_enabled?
        !FreshAfter.synchronous? && super
      end
    end
  end
end
