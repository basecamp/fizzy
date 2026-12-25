# Lets an API client send a create again under the same Idempotency-Key without making it twice
# (IdempotentRequest, docs/api/README.md "Retrying creates safely").
#
# Every POST honors a key, when it is a JSON request from a signed-in client: its controller needn't
# say anything. The key is claimed just before the action runs, once every access check and
# precondition has passed, so a resend is checked against the user's access as it stands now. A
# resend of a create that already ran is answered from what the first attempt left: an action that
# answered without a body (most toggles and state changes) answers the same status again; one that
# rendered a record wraps its writes in +idempotently+, which returns the record, and defines
# +replay_idempotent_create+ to show it again, found within the user's access as it stands now. A
# record rendered with no way to show it again (a secret shown once) answers a resend 409
# idempotency_unreplayable, and nothing runs twice.
#
# An action with create-only preconditions (a storage or export limit, a card that takes comments)
# declares +honors_idempotency_keys+ where its access checks end and those preconditions begin. Its
# key is claimed there instead, so a resend shows what was already made, though a precondition that
# has changed since would now refuse it.
#
# A controller whose POSTs aren't API creates (signing in, OAuth, webhook receivers) declares
# +ignores_idempotency_keys+ and why. While keys aren't advertised, those and the actions disabled in
# config/idempotency.yml ignore the header; once they are, they refuse a keyed POST (400
# idempotency_unsupported) rather than run it unguarded, since a client that saw the origin advertise
# expects every create to honor its key.
module IdempotencyKeys
  extend ActiveSupport::Concern

  KEY_HEADER = "Idempotency-Key"
  REPLAYED_HEADER = "Idempotent-Replayed"

  included do
    class_attribute :idempotency_keys_ignored, instance_accessor: false, default: {}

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

    rescue_from IdempotentRequest::Unreplayable do
      refuse_idempotency_key :conflict, "idempotency_unreplayable",
        "An earlier request with this #{KEY_HEADER} succeeded, and its answer can't be shown again. Check what it made rather than sending it again."
    end

    rescue_from IdempotentRequest::Unavailable do
      response.headers["Retry-After"] = "1"
      refuse_idempotency_key :service_unavailable, "idempotency_unavailable", "Requests with an #{KEY_HEADER} can't be taken right now, so this one wasn't run. Send it again."
    end
  end

  class_methods do
    # Claims the key at this point in the callbacks rather than just before the action.
    def honors_idempotency_keys(only:)
      around_action :honor_idempotency_key, only: only
    end

    # For POSTs that aren't API creates. The reason is required: it is what the route coverage test
    # (IdempotencyKeysCoverageTest) reads.
    def ignores_idempotency_keys(because:, only: nil)
      raise ArgumentError, "Say why #{name} ignores Idempotency-Key" if because.blank?

      actions = only ? Array(only).map(&:to_s) : [ :all ]
      self.idempotency_keys_ignored = idempotency_keys_ignored.merge(actions.index_with(because))
    end

    def idempotency_keys_ignored_because(action)
      idempotency_keys_ignored[action.to_s] || idempotency_keys_ignored[:all]
    end
  end

  private
    def honor_idempotency_key(&rest)
      if honoring_idempotency_key?
        honoring_idempotency_key(&rest)
      else
        yield
      end
    end

    # The default claim, just before the action, for every action that didn't declare an earlier one.
    def send_action(...)
      if @idempotent_request
        running_idempotently { super }
      elsif honoring_idempotency_key?
        honoring_idempotency_key { running_idempotently { super } }
      else
        super
      end
    end

    def honoring_idempotency_key?
      keyed_api_create? && Current.identity.present? && honors_idempotency_keys?
    end

    def keyed_api_create?
      request.post? && request.format.json? && !request.headers[KEY_HEADER].nil?
    end

    def honors_idempotency_keys?
      self.class.idempotency_keys_ignored_because(action_name).nil? && IdempotentRequest.honors?(idempotent_action)
    end

    def honoring_idempotency_key
      request_digest, legacy_request_digest = idempotent_request_digests
      @idempotent_request = IdempotentRequest.new key: IdempotentRequest::Key.parse(request.headers[KEY_HEADER]), action: idempotent_action,
        scope: [ Current.account&.id, Current.identity.id, idempotency_client ], request_digest: request_digest, legacy_request_digest: legacy_request_digest

      if answer = @idempotent_request.start
        replay_idempotent answer
      else
        begin
          yield
        ensure
          @idempotent_request.settle
        end
      end
    end

    def running_idempotently
      @idempotent_request.run do
        yield
        idempotent_answer
      end
    end

    # What a resend is answered with. A record an action made counts only where the controller can
    # show it again; any other body can't be replayed.
    def idempotent_answer
      record_id = @idempotent_record&.id if respond_to?(:replay_idempotent_create, true)

      IdempotentRequest::Answer.new status: response.status, location: response.location, record_id: record_id,
        replayable: record_id.present? || response.body.empty? || response.redirection?
    end

    def replay_idempotent(answer)
      response.headers[REPLAYED_HEADER] = "true"

      if answer.record_id
        replay_idempotent_create answer.record_id
      else
        head answer.status, **{ location: answer.location }.compact
      end
    end

    def refuse_unhonored_idempotency_key?
      keyed_api_create? && IdempotentRequest.advertising? && !honoring_idempotency_key?
    end

    def refuse_unhonored_idempotency_key
      ActiveSupport::Notifications.instrument "outcome.idempotent_request", action: idempotent_action, outcome: :unsupported
      refuse_idempotency_key :bad_request, "idempotency_unsupported",
        "This request doesn't honor an #{KEY_HEADER}, so it wasn't run. Send it again without one."
    end

    # Runs the create's writes in one transaction. They return the record they made, which a resend
    # shows again through the controller's +replay_idempotent_create+.
    def idempotently(&writes)
      @idempotent_record = \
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

    # The method, the route's path parameters, the query, the formats asked for, the body's media type
    # and the body, so a resend matches and a different request under the same key doesn't: respond_to
    # may pick any of the formats asked for, not just the first. Files count by their bytes, and so
    # does a body Rails doesn't parse into parameters.
    #
    # And the legacy digest, of the method, path parameters, query and parsed body alone, which
    # markers written before the rest counted have (IdempotentRequest#same_request?).
    def idempotent_request_digests
      query, body = digestible(request.query_parameters), digestible(request.request_parameters)

      [ IdempotentRequest.digest([ request.request_method, request.path_parameters, query, \
          request.formats.map(&:to_s), request.media_type, body, unparsed_body_digest ]),
        IdempotentRequest.digest([ request.request_method, request.path_parameters, query, body ]) ]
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

    def unparsed_body_digest
      unless request.form_data? || ActionDispatch::Request.parameter_parsers.key?(request.content_mime_type&.symbol)
        # Held once: after something has read the raw post, each call to request.body is a new
        # StringIO, and reading a fresh one in the loop would never reach its end.
        body = request.body
        digest = Digest::SHA256.new
        body.rewind

        while chunk = body.read(1.megabyte)
          digest << chunk
        end

        body.rewind
        digest.hexdigest
      end
    end
end
