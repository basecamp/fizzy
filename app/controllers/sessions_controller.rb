class SessionsController < ApplicationController
  include ActionPack::Passkey::Request

  disallow_account_scope
  require_unauthenticated_access except: :destroy
  ignores_idempotency_keys because: "Signing in starts a session or sends a code, and nobody is signed in to scope a key to"
  rate_limit to: 10, within: 3.minutes, only: :create, with: :rate_limit_exceeded

  layout "public"

  def new
    @authentication_options = passkey_authentication_options
    @email_address = hinted_address
  end

  def create
    if identity = Identity.find_by(email_address: email_address)
      sign_in identity
    elsif Account.accepting_signups?
      sign_up
    else
      redirect_to_fake_session_magic_link email_address
    end
  end

  def destroy
    terminate_session

    respond_to do |format|
      format.html { redirect_to_logout_url }
      format.json { head :no_content }
    end
  end

  private
    def magic_link_from_sign_in_or_sign_up
      if identity = Identity.find_by_email_address(email_address)
        identity.send_magic_link
      else
        signup = Signup.new(email_address: email_address)
        signup.create_identity if signup.valid?(:identity_creation) && Account.accepting_signups?
      end
    end

    def email_address
      params.expect(:email_address)
    end

    # An app that sent someone here to sign in may have hinted at who
    # (login_hint), and sign-in starts with that address filled in. It's read
    # from the authorization request saved for after sign-in, the one place it
    # is kept, never from this page's URL, so no access log or browser history
    # keeps it.
    def hinted_address
      Oauth.login_hint(saved_oauth_authorization_parameters["login_hint"])
    end

    def saved_oauth_authorization_parameters
      saved, prefix = session[:return_to_after_authenticating].to_s, "#{new_oauth_authorization_url(script_name: nil)}?"
      saved.start_with?(prefix) ? Rack::Utils.parse_query(saved.delete_prefix(prefix)) : {}
    rescue ArgumentError
      {}
    end

    def rate_limit_exceeded
      rate_limit_exceeded_message = "Try again later."

      respond_to do |format|
        format.html { redirect_to new_session_path, alert: rate_limit_exceeded_message }
        format.json { render json: { message: rate_limit_exceeded_message }, status: :too_many_requests }
      end
    end

    def sign_in(identity)
      redirect_to_session_magic_link identity.send_magic_link
    end

    def sign_up
      signup = Signup.new(email_address: email_address)

      if signup.valid?(:identity_creation)
        magic_link = signup.create_identity
        redirect_to_session_magic_link magic_link
      else
        respond_to do |format|
          format.html { redirect_to new_session_path, alert: "Something went wrong" }
          format.json { render json: { message: "Something went wrong" }, status: :unprocessable_entity }
        end
      end
    end
end
