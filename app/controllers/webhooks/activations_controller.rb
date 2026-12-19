class Webhooks::ActivationsController < ApplicationController
  include BoardScoped

  before_action :ensure_admin

  def create
    @webhook = idempotently { @board.webhooks.find(params[:webhook_id]).tap(&:activate) }

    respond_to do |format|
      format.html { redirect_to @webhook }
      format.json { render_activated_webhook }
    end
  end

  private
    def replay_idempotent_create(webhook_id)
      @webhook = @board.webhooks.find(webhook_id)
      render_activated_webhook
    end

    def render_activated_webhook
      render "webhooks/show", formats: :json, status: :created
    end
end
