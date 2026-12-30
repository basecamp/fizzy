module Fizzy
  module Saas
    # The token Fizzy and Queenbee present to each other, read from the environment. Development and test
    # fall back to a default that isn't a secret. Every other environment refuses to boot without a token.
    module QueenbeeApiToken
      LOCAL_DEFAULT = "fizzy-development-token"

      class MissingToken < StandardError; end

      class << self
        def current
          if token = ENV["QUEENBEE_API_TOKEN"].presence
            token
          elsif Rails.env.local?
            LOCAL_DEFAULT
          elsif required?
            raise MissingToken, "QUEENBEE_API_TOKEN is missing or blank, and only development and test have a default"
          end
        end

        def previous
          token = ENV["QUEENBEE_API_TOKEN_PREVIOUS"]

          if token&.blank? && required?
            raise MissingToken, "QUEENBEE_API_TOKEN_PREVIOUS is set but blank. Give it a token or unset it"
          end

          token.presence
        end

        private
          # SECRET_KEY_BASE_DUMMY is asset precompilation in the Dockerfile, which boots the production
          # environment with no runtime secrets.
          def required?
            !Rails.env.local? && !ENV["SECRET_KEY_BASE_DUMMY"]
          end
      end
    end
  end
end
