class Signups::CompletionsController < ApplicationController
  wrap_parameters :signup, include: %i[ full_name ]

  layout "public"

  disallow_account_scope
  ignores_idempotency_keys because: "Completing a signup is a browser form that makes the first account, outside any account a key is scoped to"

  def new
    @signup = Signup.new(identity: Current.identity)
  end

  def create
    @signup = Signup.new(signup_params)

    if @signup.complete
      welcome_to_account
    else
      invalid_signup
    end
  end

  private
    def signup_params
      params.expect(signup: %i[ full_name ]).with_defaults(identity: Current.identity)
    end

    def welcome_to_account
      respond_to do |format|
        format.html do
          if return_to = pending_oauth_authorization_url
            redirect_to return_to
          else
            flash[:welcome_letter] = true
            redirect_to landing_url(script_name: @signup.account.slug)
          end
        end

        format.json { head :created }
      end
    end

    # Someone sent to sign in by an app, who signed up instead, goes on to
    # connect it, as signing in would have taken them. Only an authorization
    # request is picked up: anything else saved was a page in someone else's
    # account.
    def pending_oauth_authorization_url
      if session[:return_to_after_authenticating].to_s.start_with?("#{new_oauth_authorization_url(script_name: nil)}?")
        session.delete(:return_to_after_authenticating)
      end
    end

    def invalid_signup
      respond_to do |format|
        format.html { render :new, status: :unprocessable_entity }
        format.json { render json: { errors: @signup.errors.full_messages }, status: :unprocessable_entity }
      end
    end
end
