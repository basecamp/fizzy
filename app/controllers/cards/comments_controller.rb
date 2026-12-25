class Cards::CommentsController < ApplicationController
  wrap_parameters :comment, include: %i[ body created_at ]
  include CardScoped

  honors_idempotency_keys only: :create

  before_action :set_comment, only: %i[ show edit update destroy ]
  before_action :ensure_creatorship, only: %i[ edit update destroy ]
  before_action :ensure_card_is_commentable, only: :create

  def index
    set_page_and_extract_portion_from @card.comments.chronologically
  end

  def create
    @comment = idempotently { @card.comments.create!(comment_params) }

    respond_to do |format|
      format.turbo_stream
      format.json { render_created_comment }
    end
  rescue ActiveRecord::RecordInvalid => error
    respond_to do |format|
      format.turbo_stream { head :unprocessable_entity }
      format.json { render json: error.record.errors, status: :unprocessable_entity }
    end
  end

  def show
  end

  def edit
  end

  def update
    @comment.update! comment_params

    respond_to do |format|
      format.turbo_stream
      format.json { render :show }
    end
  rescue ActiveRecord::RecordInvalid => error
    respond_to do |format|
      format.turbo_stream { head :unprocessable_entity }
      format.json { render json: error.record.errors, status: :unprocessable_entity }
    end
  end

  def destroy
    @comment.destroy

    respond_to do |format|
      format.turbo_stream
      format.json { head :no_content }
    end
  end

  private
    def replay_idempotent_create(comment_id)
      @comment = @card.comments.find(comment_id)
      render_created_comment
    end

    def render_created_comment
      render :show, formats: :json, status: :created, location: card_comment_path(@card, @comment, format: :json)
    end

    def set_comment
      @comment = @card.comments.find(params[:id])
    end

    def ensure_creatorship
      head :forbidden if Current.user != @comment.creator
    end

    def ensure_card_is_commentable
      head :forbidden unless @card.commentable?
    end

    def comment_params
      params.expect(comment: [ :body, :created_at ])
    end
end
