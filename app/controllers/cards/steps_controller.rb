class Cards::StepsController < ApplicationController
  wrap_parameters :step, include: %i[ content completed ]

  include CardScoped

  before_action :set_step, only: %i[ show edit update destroy ]

  def index
    fresh_when etag: @card.steps
  end

  def create
    @step = idempotently { @card.steps.create!(step_params) }

    respond_to do |format|
      format.turbo_stream
      format.json { render_created_step }
    end
  end

  def show
  end

  def edit
  end

  def update
    @step.update!(step_params)

    respond_to do |format|
      format.turbo_stream
      format.json { render :show }
    end
  end

  def destroy
    @step.destroy!

    respond_to do |format|
      format.turbo_stream
      format.json { head :no_content }
    end
  end

  private
    def replay_idempotent_create(step_id)
      @step = @card.steps.find(step_id)
      render_created_step
    end

    def render_created_step
      render :show, formats: :json, status: :created, location: card_step_path(@card, @step, format: :json)
    end

    def set_step
      @step = @card.steps.find(params[:id])
    end

    def step_params
      params.expect(step: [ :content, :completed ])
    end
end
