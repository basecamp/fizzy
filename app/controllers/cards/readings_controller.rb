class Cards::ReadingsController < ApplicationController
  include CardScoped

  # The card page's beacon marks it read whenever the page shows. Nothing the browser reads next waits on that.
  skip_fresh_after only: :create, if: -> { request.format.turbo_stream? }

  def create
    @notification = @card.read_by(Current.user)
    record_board_access

    respond_to do |format|
      format.turbo_stream
      format.json { head :created }
    end
  end

  def destroy
    @notification = @card.unread_by(Current.user)
    record_board_access

    respond_to do |format|
      format.turbo_stream
      format.json { head :no_content }
    end
  end

  private
    def record_board_access
      @card.board.accessed_by(Current.user)
    end
end
