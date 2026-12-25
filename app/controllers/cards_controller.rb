class CardsController < ApplicationController
  wrap_parameters :card, include: %i[ title description image created_at last_active_at ]

  include FilterScoped, SearchRateLimiting

  limit_searches only: :index

  before_action :set_board, only: %i[ create ]
  honors_idempotency_keys only: :create
  before_action :set_card, only: %i[ show edit update destroy ]
  before_action :redirect_if_drafted, only: :show
  before_action :ensure_permission_to_administer_card, only: %i[ destroy ]

  def index
    set_page_and_extract_portion_from @filter.cards
  end

  def create
    respond_to do |format|
      format.html do
        card = Current.user.draft_new_card_in(@board)
        redirect_to card_draft_path(card)
      end

      format.json do
        @card = idempotently { @board.cards.create! card_params.merge(creator: Current.user, status: "published") }
        render_created_card
      rescue ActiveRecord::RecordInvalid => error
        render json: error.record.errors, status: :unprocessable_entity
      end
    end
  end

  def show
  end

  def edit
  end

  def update
    @card.update! card_params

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
    @card.destroy!

    respond_to do |format|
      format.html { redirect_to @card.board, notice: "Card deleted" }
      format.json { head :no_content }
    end
  end

  private
    def replay_idempotent_create(card_id)
      @card = Current.user.accessible_cards.published.find(card_id)
      render_created_card
    end

    def render_created_card
      render :show, formats: :json, status: :created, location: card_path(@card, format: :json)
    end

    def searching?
      @filter.terms.present?
    end

    def set_board
      @board = Current.user.boards.find params[:board_id]
    end

    def set_card
      @card = Current.user.accessible_cards.find_by!(number: params[:id])
    end

    def redirect_if_drafted
      redirect_to card_draft_path(@card) if @card.drafted?
    end

    def ensure_permission_to_administer_card
      head :forbidden unless Current.user.can_administer_card?(@card)
    end

    def card_params
      params.expect(card: [ :title, :description, :image, :created_at, :last_active_at ])
    end
end
