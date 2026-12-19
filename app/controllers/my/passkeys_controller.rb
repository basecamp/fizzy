class My::PasskeysController < ApplicationController
  disallow_oauth_grants
  ignores_idempotency_keys only: :create, because: "Registering a passkey answers its own one-time challenge, and a second registration of the same credential is refused"

  include ActionPack::Passkey::Request

  before_action :set_passkey, only: %i[ edit update destroy ]

  def index
    @passkeys = Current.identity.passkeys.order(name: :asc, created_at: :desc)
    @registration_options = passkey_registration_options(holder: Current.identity)
  end

  def create
    passkey = Current.identity.passkeys.register(passkey_registration_params)

    redirect_to edit_my_passkey_path(passkey, created: true)
  rescue ActiveRecord::RecordNotUnique
    redirect_to my_passkeys_path, alert: "That passkey is already registered."
  rescue ActionPack::WebAuthn::Error
    redirect_to my_passkeys_path, alert: "We couldn't register that passkey. Please try again."
  end

  def edit
  end

  def update
    @passkey.update!(params.expect(passkey: [ :name ]))
    redirect_to my_passkeys_path
  end

  def destroy
    @passkey.destroy!
    redirect_to my_passkeys_path
  end

  private
    def set_passkey
      @passkey = Current.identity.passkeys.find(params[:id])
    end
end
