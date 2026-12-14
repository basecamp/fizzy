# "Use a different account?" on the consent screen, and "Sign in again" for a
# request that asks for prompt=login. Signs the person out, then brings whoever
# signs in next back to the same authorization request. The request is rebuilt
# from its parameters once they have passed every check the consent screen's
# did, never taken as a URL, so the only place this can return anyone to is
# consent for that request (resume_url). The account choice isn't carried: it
# was the signed-out identity's, so the account check that guards granting
# doesn't apply here. The resource is carried, so an audienced request comes
# back as one, and its consent asks the new identity to pick an account. A
# plausible login_hint is carried too, and fills in sign-in from there
# (SessionsController#new), unless it names the person switching away to
# someone else.
class Oauth::Authorizations::SwitchesController < Oauth::AuthorizationsController
  # Account eligibility belongs to the identity being signed out, so neither
  # account check applies; the request-level audience check still does.
  skip_before_action :set_account, :set_accounts, :require_consent_as_shown
  before_action :require_browser_session

  # Measured as it will be saved: without the hint, when leaving the hinted
  # address, which can bring a request back inside the limit.
  def create
    if fits_in_session?(return_to = switch_resume_url)
      terminate_session
      reset_session
      session[:return_to_after_authenticating] = return_to

      redirect_to login_url, allow_other_host: true
    else
      refuse_unresumable_request
    end
  end

  private
    # Someone choosing another account is neither offered the address they're
    # leaving at sign-in nor asked about it again at consent: leaving it
    # answered the hint. Someone signing in again as themselves (Sign in again
    # posts prompt=login) keeps it, and is offered it.
    def switch_resume_url
      if leaving_hinted_address?
        new_oauth_authorization_url(script_name: nil, **authorization_request_params.except(:login_hint))
      else
        resume_url
      end
    end

    def leaving_hinted_address?
      !prompt_values.include?("login") && login_hint&.casecmp?(Current.identity.email_address)
    end

    # Switching signs a browser out. A request authenticated by a bearer token
    # has no session to end, so it is refused rather than half-handled.
    def require_browser_session
      unless Current.session
        render_error "access_denied", "Switching requires a browser session", status: :forbidden,
          message: "Switching to someone else works only in a browser where you've signed in to Fizzy."
      end
    end

    # Switching identity is a POST but authorizes nothing, so a metadata
    # document client is only read here, never registered.
    def persist_metadata_document?
      false
    end
end
