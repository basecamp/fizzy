module Fizzy
  module Saas
    # Hosted Fizzy answers only for the host name it builds its own URLs on: the environment's
    # action_controller.default_url_options host (app.fizzy.do, app.fizzy-staging.com, a beta's
    # APP_FQDN). Rails checks Host and the last X-Forwarded-Host entry, and refuses a request naming
    # any other host in either with a 403. Our proxies pass a client's X-Forwarded-Host through
    # (kamal-proxy --forward-headers), so the check is here rather than at the load balancer.
    #
    # /up stays open to any host, for the proxies' health checks. The refusal is marked no-store, so
    # a cache in front never keeps it for a URL.
    module HostAuthorization
      extend self

      def configure(config)
        config.hosts = [ config.action_controller.default_url_options.fetch(:host) ]
        config.host_authorization = options
      end

      def options
        { exclude: ->(request) { request.path == "/up" }, response_app: Refusal.new }
      end

      class Refusal < ActionDispatch::HostAuthorization::DefaultResponseApp
        def call(env)
          super.tap { |_status, headers, _body| headers["cache-control"] = "no-store" }
        end
      end
    end
  end
end
