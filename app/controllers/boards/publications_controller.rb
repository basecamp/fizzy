class Boards::PublicationsController < ApplicationController
  include BoardScoped

  before_action :ensure_permission_to_admin_board

  def create
    idempotently { @board.tap(&:publish) }

    respond_to do |format|
      format.turbo_stream
      format.json { render_published_board }
    end
  end

  def destroy
    @board.unpublish
    @board.reload

    respond_to do |format|
      format.turbo_stream
      format.json { head :no_content }
    end
  end

  private
    # The board a resend shows again is the one the request names, found within the user's access
    # as it stands now.
    def replay_idempotent_create(_board_id)
      render_published_board
    end

    def render_published_board
      render partial: "boards/board", formats: :json, locals: { board: @board }, status: :created
    end
end
