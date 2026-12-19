require "test_helper"

# Every POST the app routes honors Idempotency-Key (IdempotencyKeys), or says why it doesn't. A key
# is honored only for a signed-in client, so an action that doesn't require one isn't covered.
class IdempotencyKeysCoverageTest < ActiveSupport::TestCase
  # Routes to controllers the app doesn't own, so can't declare ignores_idempotency_keys on, by
  # controller path prefix.
  NOT_OURS = {
    "action_mailbox/" => "Rails' inbound email webhooks, from a mail provider, authenticated by its password",
    "rails/conductor/" => "Rails' development-only inbound email tools",
    "my/passkey_challenges" => "ActionPack::Passkey's challenge, read before anyone is signed in and spent by the ceremony it starts"
  }

  NOT_OURS_IN_SAAS = {
    "queenbee/" => "Billing's webhooks, from Queenbee, authenticated by its signature: not creates an API client sends"
  }

  # Sorts each POST a route set reaches, mounted engines' included, into covered, excluded with a
  # reason, uncovered, or dead (no action behind it, so a request is a 404).
  class Coverage
    Route = Data.define(:action, :reason)

    attr_reader :covered, :excluded, :uncovered, :dead

    def initialize(route_set, not_ours)
      @not_ours = not_ours
      @covered, @excluded, @uncovered, @dead = [], [], [], []
      walk route_set
    end

    def not_ours_unused
      @not_ours.keys.reject { |prefix| excluded.any? { it.action.start_with?(prefix) } }
    end

    private
      def walk(route_set)
        route_set.routes.each do |route|
          if engine = mounted_engine(route)
            walk engine.routes
          elsif route.verb.to_s.split("|").include?("POST") && route.defaults[:controller]
            sort route.defaults[:controller], route.defaults[:action]
          end
        end
      end

      def mounted_engine(route)
        app = route.app.respond_to?(:app) ? route.app.app : route.app
        app if app.is_a?(Class) && app < Rails::Engine
      end

      def sort(controller_path, action)
        name = "#{controller_path}##{action}"

        unless [ covered, excluded, uncovered, dead ].any? { |routes| routes.any? { it.action == name } }
          controller = "#{controller_path}_controller".camelize.safe_constantize

          if (prefix = @not_ours.keys.find { name.start_with?(it) })
            excluded << Route.new(name, @not_ours[prefix])
          elsif controller.nil? || !answers?(controller, action)
            dead << Route.new(name, "no action")
          elsif !controller.include?(IdempotencyKeys)
            uncovered << Route.new(name, "#{controller.name} doesn't include IdempotencyKeys")
          elsif (reason = controller.idempotency_keys_ignored_because(action))
            excluded << Route.new(name, reason)
          elsif !requires_authentication?(controller, action)
            uncovered << Route.new(name, "#{controller.name} doesn't require a signed-in client for #{action}")
          else
            covered << Route.new(name, nil)
          end
        end
      end

      # Whether require_authentication runs before the action. Only conditions from only:/except:
      # can be read without a request; any other condition counts as not requiring it.
      def requires_authentication?(controller, action)
        instance = controller.new.tap { it.action_name = action }

        controller._process_action_callbacks.any? do |callback|
          callback.kind == :before && callback.filter == :require_authentication &&
            conditions(callback, :@if).all? { readable?(it) && it.match?(instance) } &&
            conditions(callback, :@unless).none? { !readable?(it) || it.match?(instance) }
        end
      end

      def conditions(callback, kind) = Array(callback.instance_variable_get(kind))
      def readable?(condition) = condition.is_a?(AbstractController::Callbacks::ActionFilter)

      def answers?(controller, action)
        controller.action_methods.include?(action) || controller.new.send(:template_exists?, action, controller._prefixes)
      end
  end

  module Fixtures
    class UncoveredController < ActionController::Base
      def create = head(:created)
    end

    class CoveredController < ApplicationController
      def create = head(:created)
    end

    class UnauthenticatedController < ApplicationController
      allow_unauthenticated_access only: :create
      def create = head(:created)
    end

    class ExcludedController < ApplicationController
      ignores_idempotency_keys because: "A test's reason"
      def create = head(:created)
    end

    class DeadController < ApplicationController
    end
  end

  test "every POST honors Idempotency-Key, or says why not" do
    coverage = Coverage.new(Rails.application.routes, not_ours)

    assert_empty coverage.uncovered.map { "#{it.action}: #{it.reason}" }
    assert_includes coverage.covered.map(&:action), "cards#create"
    assert_includes coverage.covered.map(&:action), "cards/assignments#create"
    assert_includes coverage.covered.map(&:action), "active_storage/direct_uploads#create"
    assert coverage.excluded.all? { it.reason.present? }
  end

  test "every route not ours is still routed, so the list can't outlive what it excuses" do
    assert_empty Coverage.new(Rails.application.routes, not_ours).not_ours_unused
  end

  test "every kill switch names an action that honors keys" do
    covered = Coverage.new(Rails.application.routes, not_ours).covered.map(&:action)

    assert_empty Rails.configuration.x.idempotency.disabled.to_a - covered
  end

  test "the check finds a new POST that takes no key" do
    routes = ActionDispatch::Routing::RouteSet.new
    routes.draw do
      post "/uncovered" => "idempotency_keys_coverage_test/fixtures/uncovered#create"
      post "/covered" => "idempotency_keys_coverage_test/fixtures/covered#create"
      post "/unauthenticated" => "idempotency_keys_coverage_test/fixtures/unauthenticated#create"
      post "/excluded" => "idempotency_keys_coverage_test/fixtures/excluded#create"
      post "/dead" => "idempotency_keys_coverage_test/fixtures/dead#create"
    end

    coverage = Coverage.new(routes, {})

    assert_equal %w[ uncovered unauthenticated ].map { "idempotency_keys_coverage_test/fixtures/#{it}#create" }, coverage.uncovered.map(&:action)
    assert_equal [ "idempotency_keys_coverage_test/fixtures/covered#create" ], coverage.covered.map(&:action)
    assert_equal [ Coverage::Route.new("idempotency_keys_coverage_test/fixtures/excluded#create", "A test's reason") ], coverage.excluded
    assert_equal [ "idempotency_keys_coverage_test/fixtures/dead#create" ], coverage.dead.map(&:action)
  end

  test "ignoring keys takes a reason" do
    assert_raises(ArgumentError) do
      Class.new(ApplicationController) { ignores_idempotency_keys because: " " }
    end
  end

  private
    def not_ours
      Fizzy.saas? ? NOT_OURS.merge(NOT_OURS_IN_SAAS) : NOT_OURS
    end
end
