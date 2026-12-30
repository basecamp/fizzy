class BoardsController < ApplicationController
  wrap_parameters :board, include: %i[ name all_access auto_postpone_period_in_days public_description ]

  include FilterScoped, SearchRateLimiting

  limit_searches only: :show

  before_action :set_board, except: %i[ index new create ]
  before_action :ensure_permission_to_admin_board, only: %i[ update destroy ]

  def index
    set_page_and_extract_portion_from Current.user.boards.ordered_by_recently_accessed.includes(creator: :identity)
    fresh_when etag: @page.records
  end

  def show
    if @filter.used?(ignore_boards: true) && !columns_view?
      show_filtered_cards
    else
      show_columns
    end
  end

  def new
    @board = Board.new
  end

  def create
    @board = idempotently { Board.create! board_params.with_defaults(all_access: true) }

    respond_to do |format|
      format.html { redirect_to board_path(@board) }
      format.json { render_created_board }
    end
  end

  def edit
    selected_user_ids = @board.users.ids
    @selected_users, @unselected_users = \
      @board.account.users.active.alphabetically.includes(:identity).partition { |user| selected_user_ids.include? user.id }
  end

  def update
    @board.update! board_params
    @board.accesses.revise granted: grantees, revoked: revokees if grantees_changed?

    respond_to do |format|
      format.html do
        if @board.accessible_to?(Current.user)
          redirect_to edit_board_path(@board), notice: "Saved"
        else
          redirect_to root_path, notice: "Saved (you were removed from the board)"
        end
      end
      format.json do
        if @board.accessible_to?(Current.user)
          render :show
        else
          head :no_content
        end
      end
    end
  end

  def destroy
    @board.destroy

    respond_to do |format|
      format.html { redirect_to root_path }
      format.json { head :no_content }
    end
  end

  private
    def replay_idempotent_create(board_id)
      @board = Current.user.boards.find(board_id)
      render_created_board
    end

    def render_created_board
      render :show, formats: :json, status: :created, location: board_path(@board, format: :json)
    end

    def searching?
      @filter.terms.present?
    end

    def set_board
      @board = Current.user.boards.find params[:id]
    end

    def ensure_permission_to_admin_board
      unless Current.user.can_administer_board?(@board)
        head :forbidden
      end
    end

    def grantees_changed?
      params.key?(:user_ids)
    end

    def columns_view?
      params[:view] == "columns"
    end

    def show_filtered_cards
      @filter.board_ids = [ @board.id ]
      set_page_and_extract_portion_from @filter.cards
    end

    def show_columns
      cards = @board.cards.awaiting_triage.latest.with_golden_first.preloaded
      cards = @filter.apply_to(cards) if @filter.used?(ignore_boards: true)
      set_page_and_extract_portion_from cards
      fresh_when etag: [ @board, @page.records, @user_filtering, Current.account ]
    end

    def board_params
      params.expect(board: [ :name, :all_access, :auto_postpone_period_in_days, :public_description ])
    end

    def grantees
      @board.account.users.active.where id: grantee_ids
    end

    def revokees
      @board.users.where.not id: grantee_ids
    end

    def grantee_ids
      params.fetch :user_ids, []
    end
end
