# Lets an API client send a create again under the same Idempotency-Key without making it twice
# (IdempotentRequest, docs/api/README.md "Retrying creates safely").
#
# An action opts in with +honors_idempotency_keys+, declared where its access checks end and its
# create-only preconditions begin: a resend is answered by the user's access as it stands now, and a
# precondition that has changed since can't refuse what was already made. The action wraps its writes
# in +idempotently+, which runs them in one transaction and returns the record they made. A resend of a
# create that already ran shows that record as it is now, through the controller's
# +replay_idempotent_create+, which finds it within the user's access as it stands now.
#
# Only JSON requests are honored. While no action advertises keys, actions that don't opt in ignore the
# header; once one does, they refuse a keyed POST (400 idempotency_unsupported), since a client that
# saw an action advertise expects every create on the origin to honor its key.
module IdempotencyKeys
  extend ActiveSupport::Concern

  KEY_HEADER = "Idempotency-Key"
  HONORED_HEADER = "Idempotency-Key-Honored"
  REPLAYED_HEADER = "Idempotent-Replayed"

  included do
    class_attribute :idempotency_key_actions, instance_accessor: false, default: []

    before_action :refuse_unhonored_idempotency_key, if: :refuse_unhonored_idempotency_key?

    rescue_from IdempotentRequest::Key::Invalid do |error|
      refuse_idempotency_key :bad_request, "idempotency_key_invalid", error.message
    end

    rescue_from IdempotentRequest::Expired do
      refuse_idempotency_key :gone, "idempotency_key_expired",
        "This #{KEY_HEADER} has expired, so the request wasn't run. If it may have been made already, check before sending it again with a new key."
    end

    rescue_from IdempotentRequest::KeyReused do
      refuse_idempotency_key :unprocessable_entity, "idempotency_key_reused", "This #{KEY_HEADER} was already used for a different request."
    end

    rescue_from IdempotentRequest::InProgress do
      response.headers["Retry-After"] = "1"
      refuse_idempotency_key :conflict, "idempotency_in_progress", "An earlier request with this #{KEY_HEADER} is still being processed. Send it again."
    end

    rescue_from IdempotentRequest::OutcomeUnknown do
      refuse_idempotency_key :conflict, "idempotency_outcome_unknown",
        "An earlier request with this #{KEY_HEADER} ended without a known outcome. Check whether it was made before sending it again with a new key."
    end

    rescue_from IdempotentRequest::Unavailable do
      response.headers["Retry-After"] = "1"
      refuse_idempotency_key :service_unavailable, "idempotency_unavailable", "Requests with an #{KEY_HEADER} can't be taken right now, so this one wasn't run. Send it again."
    end
  end

  class_methods do
    def honors_idempotency_keys(only:)
      self.idempotency_key_actions += Array(only).map(&:to_s)
      around_action :honor_idempotency_key, only: only
    end

    # For the endpoint a client probes to learn whether the origin honors keys.
    def advertises_idempotency_keys(only:)
      before_action :advertise_idempotency_keys_for_origin, only: only
    end
  end

  private
    def honor_idempotency_key(&action)
      if request.format.json?
        advertise_idempotency_keys
        honoring_idempotency_key(request.headers[KEY_HEADER], &action)
      else
        yield
      end
    end

    def honoring_idempotency_key(header)
      if header
        @idempotent_request = IdempotentRequest.new key: IdempotentRequest::Key.parse(header), action: idempotent_action,
          scope: [ Current.account.id, Current.user.id, idempotency_client ], request_digest: idempotent_request_digest

        if record_id = @idempotent_request.start
          response.headers[REPLAYED_HEADER] = "true"
          replay_idempotent_create record_id
        else
          begin
            yield
          ensure
            @idempotent_request.settle
          end
        end
      else
        yield
      end
    end

    def advertise_idempotency_keys
      response.headers[HONORED_HEADER] = "?1" if IdempotentRequest.advertised?(idempotent_action)
    end

    def advertise_idempotency_keys_for_origin
      response.headers[HONORED_HEADER] = "?1" if request.format.json? && IdempotentRequest.advertising?
    end

    def refuse_unhonored_idempotency_key?
      request.post? && request.format.json? && request.headers[KEY_HEADER] && IdempotentRequest.advertising? &&
        !self.class.idempotency_key_actions.include?(action_name)
    end

    def refuse_unhonored_idempotency_key
      ActiveSupport::Notifications.instrument "outcome.idempotent_request", action: idempotent_action, outcome: :unsupported
      refuse_idempotency_key :bad_request, "idempotency_unsupported",
        "This request doesn't honor an #{KEY_HEADER}, so it wasn't run. Send it again without one."
    end

    # Runs the create's writes in one transaction. They return the record they made.
    def idempotently(&writes)
      if @idempotent_request
        @idempotent_request.record(&writes)
      else
        ApplicationRecord.transaction(&writes)
      end
    end

    def refuse_idempotency_key(status, code, message)
      render json: { error: message, code: code }, status: status
    end

    # The app or token the request came through. An app's token is refreshed into new ones, so an app
    # counts by its id; a personal access token by its own; a browser's session as itself.
    def idempotency_client
      if (token = Current.access_token)
        token.oauth? ? "app/#{token.connected_app!.id}" : "token/#{token.id}"
      else
        "session"
      end
    end

    def idempotent_action
      "#{controller_path}##{action_name}"
    end

    # The method, the route's path parameters, the query and the body, so a resend matches and a
    # different request under the same key doesn't. Files count by their bytes.
    def idempotent_request_digest
      IdempotentRequest.digest [ request.request_method, request.path_parameters, \
        digestible(request.query_parameters), digestible(request.request_parameters) ]
    end

    def digestible(value)
      case value
      when Hash then value.transform_values { digestible(it) }
      when Array then value.map { digestible(it) }
      when ActionDispatch::Http::UploadedFile
        { filename: value.original_filename, content_type: value.content_type, sha256: Digest::SHA256.file(value.path).hexdigest }
      else value
      end
    end
end
