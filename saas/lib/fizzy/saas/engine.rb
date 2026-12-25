require_relative "true_client_ip"
require_relative "signup"
require_relative "authorization"
require_relative "gvl_instrumentation"
require_relative "cell"
require_relative "unprocessable_attachments"
require_relative "hotcell_pdf_previewer"
require_relative "oauth_audit_log"
require_relative "sentry_sql_redaction"
require_relative "job_memory"
require_relative "client_geo_logging"
require_relative "host_authorization"
require_relative "../../rails_ext/active_record_tasks_database_tasks.rb"

module Fizzy
  module Saas
    class Engine < ::Rails::Engine
      # moved from config/initializers/queenbee.rb
      Queenbee.host_app = Fizzy

      # Configure ActionPushNative to use the saas database
      ActiveSupport.on_load(:action_push_native_record) do
        connects_to database: { writing: :saas, reading: :saas }
      end

      initializer "fizzy_saas.assets" do |app|
        app.config.assets.paths << root.join("app/assets/stylesheets")
      end

      initializer "fizzy_saas.public_files" do |app|
        app.middleware.insert_after ActionDispatch::Static, ActionDispatch::Static, root.join("public").to_s,
          headers: app.config.public_file_server.headers
      end

      initializer "fizzy_saas.push_config", after: "action_push_native.config" do |app|
        app.paths["config/push"].unshift(root.join("config/push.yml").to_s)
      end

      initializer "fizzy.saas.mount" do |app|
        app.routes.append do
          mount Fizzy::Saas::Engine => "/", as: "saas"
        end
      end

      # After the environment files, which set the host this reads, and before the middleware is built.
      initializer "fizzy_saas.host_authorization" do |app|
        HostAuthorization.configure(app.config) unless Rails.env.local?
      end

      initializer "fizzy_saas.true_client_ip" do |app|
        app.config.middleware.insert_before ActionDispatch::RemoteIp, TrackTrueClientIp
      end

      initializer "fizzy_saas.reviewer_sign_in" do |app|
        app.config.x.reviewer_sign_in.email_address = ENV["FIZZY_REVIEWER_SIGN_IN_EMAIL"]
        app.config.x.reviewer_sign_in.code_digest = ENV["FIZZY_REVIEWER_SIGN_IN_CODE_DIGEST"]
        app.config.x.reviewer_sign_in.code_digests = ENV["FIZZY_REVIEWER_SIGN_IN_CODES"]
      end

      initializer "fizzy_saas.gvl_instrumentation" do |app|
        app.config.middleware.insert_before(Rack::Runtime, GvlInstrumentation)
      end

      # Before active_storage.configs, which is where Active Storage reads these settings off config.
      initializer "fizzy_saas.hotcell", before: "active_storage.configs" do |app|
        Cell.register!
        ::HotCell.diagnostics_controller_parent = "AdminController"

        app.config.active_storage.merge! Cell.active_storage_configuration
      end

      # to_prepare rather than after_initialize, for the same reason the client gem's retry hook is: the
      # job classes live in a reloadable engine and are redefined on every code reload, and a discard_on
      # applied once at boot would silently vanish after the first file save in development.
      initializer "fizzy_saas.unprocessable_attachments" do |app|
        app.config.to_prepare do
          UnprocessableAttachments.install!
        end
      end

      # Warns when this process is outside HOTCELL_GROUP, and when the timeout is too tight for what the
      # cell says it may take. Never fails boot: a cell that is restarting is a degraded deployment, not a
      # broken one.
      config.after_initialize do
        ::HotCell.describe_cells
      end

      initializer "fizzy_saas.solid_queue" do
        SolidQueue.on_start do
          Process.warmup
          Yabeda::Prometheus::Exporter.start_metrics_server!
        end
      end

      initializer "fizzy_saas.logging.job_memory" do
        ActiveSupport.on_load(:active_job) { include JobMemory }
      end

      initializer "fizzy_saas.logging.session" do |app|
        ActiveSupport.on_load(:action_controller_base) do
          before_action do
            if Current.identity.present?
              logger.struct(authentication: { identity: { id: Current.identity.id } })
            end

            if Current.account.present?
              logger.struct(account: { queenbee_id: Current.account.external_account_id })
            end
          end
        end
      end

      initializer "fizzy_saas.logging.client_geo" do |app|
        ActiveSupport.on_load(:action_controller_base) { include ClientGeoLogging }
      end

      # OAuth lifecycle events (Oauth::Audit) go to the structured log, which
      # production writes to Loki.
      initializer "fizzy_saas.logging.oauth_audit" do |app|
        Rails.event.subscribe(OauthAuditLog.new(app.config.structured_logging.logger)) { |event| event[:name].start_with?("oauth.") }
      end

      # Load test mocks automatically in test environment
      # The account slug is moved off PATH_INFO before routing (config/initializers/tenanting), so the
      # routes declared with filter_path_parameters are matched past it.
      initializer "fizzy_saas.logging.path_filter_prefix", after: :load_config_initializers do
        RailsStructuredLogging.path_filter.prefix = AccountSlug::PATH_INFO_MATCH
      end

      initializer "fizzy_saas.test_mocks", after: :load_config_initializers do
        if Rails.env.test?
          require_relative "testing"
        end
      end

      initializer "fizzy_saas.sentry" do
        if !Rails.env.local? && ENV["SKIP_TELEMETRY"].blank?
          Sentry.init do |config|
            config.dsn = ENV["SENTRY_DSN"]
            config.breadcrumbs_logger = %i[ active_support_logger http_logger ]
            config.send_default_pii = false
            config.release = ENV["KAMAL_VERSION"]
            config.excluded_exceptions += [ "ActiveRecord::ConcurrentMigrationError" ]

            SentrySqlRedaction.install(config)

            # Receive Rails.error.report and retry_on/discard_on report: true
            config.rails.register_error_subscriber = true
          end
        end
      end

      # Rails edge (actioncable 647ce6769c, 2026-05-28) extracted WebSocket handling
      # into ActionCable::Server::Socket, which now calls connection.handle_open /
      # handle_close *publicly*. sentry-rails (through 6.7.0 and master as of 2026-08)
      # still prepends these onto ActionCable::Connection::Base as `private`, matching
      # the old internal calling convention, so the external call raises NoMethodError
      # and every WebSocket connection dies. Restore public visibility on Sentry's
      # module until sentry-ruby adapts to the refactor.
      #
      # sentry-rails prepends its module via on_load(:action_cable_connection), which
      # fires lazily when ActionCable::Connection::Base first loads. Register our own
      # hook so it runs right after Sentry's (on_load callbacks fire in registration
      # order); doing it from after_initialize guarantees ours queues after Sentry's.
      # Remove once https://github.com/getsentry/sentry-ruby ships a compatible release.
      config.after_initialize do
        ActiveSupport.on_load(:action_cable_connection) do
          if defined?(Sentry::Rails::ActionCableExtensions::Connection)
            Sentry::Rails::ActionCableExtensions::Connection.class_eval do
              # Guard per method: a future sentry-rails may rename/remove one, and calling
              # `public` on an undefined method raises NameError — which would break SaaS
              # boot here. Only flip the visibility of methods that actually exist.
              %i[ handle_open handle_close ].each do |method|
                public method if method_defined?(method) || private_method_defined?(method)
              end
            end
          end
        end
      end

      initializer "fizzy_saas.yabeda" do
        require "prometheus/client/support/puma"

        Prometheus::Client.configuration.logger = Rails.logger
        Prometheus::Client.configuration.pid_provider = Prometheus::Client::Support::Puma.method(:worker_pid_provider)
        Yabeda::Rails.config.controller_name_case = :camel
        Yabeda::Rails.config.ignore_actions = %w[
          Rails::HealthController#show
        ]

        Yabeda::ActiveJob.install!

        require "yabeda/solid_queue"
        Yabeda::SolidQueue.install!

        Yabeda::ActionCable.configure do |config|
          config.channel_class_name = "ActionCable::Channel::Base"
        end

        require "yabeda/gvl"
        Yabeda::GVL.install!

        require "yabeda/active_support_cache"
        Yabeda::ActiveSupportCache.install!

        require "yabeda/solid_cache"
        Yabeda::SolidCache.install!

        require "yabeda/hot_cell"
        Yabeda::HotCell.install!

        require "yabeda/oauth"
        Yabeda::Oauth.install!

        require_relative "metrics"
      end

      config.before_initialize do
        config.console1984.protected_environments = %i[ production beta staging ]
        config.console1984.ask_for_username_if_empty = true
        config.console1984.base_record_class = "::SaasRecord"
        config.console1984.incinerate_after = 60.days

        config.audits1984.base_controller_class = "::Admin::AuditsController"
        config.audits1984.auditor_class = "::Identity"
        config.audits1984.auditor_name_attribute = :email_address

        if config.console1984.protected_environments.include?(Rails.env.to_sym)
          config.active_record.encryption.primary_key = ENV.fetch("ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY")
          config.active_record.encryption.deterministic_key = ENV.fetch("ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY")
          config.active_record.encryption.key_derivation_salt = ENV.fetch("ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT")
        end
      end

      config.to_prepare do
        ::Account.include Account::QueenbeeIntegration, Account::StorageLimited
        ::Identity.include Authorization::Identity, Identity::Devices
        ::Session.include Session::Devices
        ::Signup.prepend Signup
        Sessions::MagicLinksController.prepend Sessions::ReviewerSignIn
        ::User.prepend User::ReviewerEmailAddressLock
        ::Oauth::Availability.admit_as_reviewer Identity::ReviewerSignIn.method(:reviewer?)
        Users::EmailAddressesController.include Users::ReviewerEmailAddressLock
        UsersController.include Users::ReviewerMembershipLock
        ApplicationController.include Authorization::Controller
        CardsController.include(Card::StorageLimited::Creation)
        Cards::CommentsController.include(Card::StorageLimited::Commenting)
        Cards::PublishesController.include(Card::StorageLimited::Publishing)

        Notification.register_push_target(:native)

        Queenbee::Subscription.short_names = Subscription::SHORT_NAMES

        # Default to local dev QB token if not set
        Queenbee::ApiToken.token = ENV.fetch("QUEENBEE_API_TOKEN") { "69a4cfb8705913e6323f7b4c0c0cff9bd8df37da532f4375b85e9655b8100bb023591b48d308205092aa0a04dd28cb6c62d6798364a6f44cc1e675814eb148a1" } # gitleaks:allow development-only token
        # Accepted alongside the current token while a rotation is under way. Outside one it holds the
        # same value; unset (development, test) it accepts nothing extra.
        Queenbee::ApiToken.previous_token = ENV["QUEENBEE_API_TOKEN_PREVIOUS"]

        Subscription::SHORT_NAMES.each do |short_name|
          const_name = "#{short_name}Subscription"
          ::Object.send(:remove_const, const_name) if ::Object.const_defined?(const_name)
          ::Object.const_set const_name, Subscription.const_get(short_name, false)
        end
      end
    end
  end
end
