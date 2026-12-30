class Boards::ColumnsController < ApplicationController
  wrap_parameters :column, include: %i[ name color ]

  include BoardScoped, ColumnFiltering

  before_action :set_column, only: %i[ show update destroy ]

  def index
    @columns = @board.columns.sorted
    fresh_when etag: @columns
  end

  def show
    set_page_and_extract_portion_from filtered(@column.cards.active.latest.with_golden_first.preloaded)
    fresh_when etag: @page.records
  end

  def create
    @column = idempotently { @board.columns.create!(column_params) }

    respond_to do |format|
      format.turbo_stream
      format.json { render_created_column }
    end
  end

  def update
    @column.update!(column_params)

    respond_to do |format|
      format.turbo_stream
      format.json { render :show }
    end
  end

  def destroy
    @column.destroy

    respond_to do |format|
      format.html { redirect_back_or_to @board }
      format.json { head :no_content }
    end
  end

  private
    def replay_idempotent_create(column_id)
      @column = @board.columns.find(column_id)
      render_created_column
    end

    def render_created_column
      render :show, formats: :json, status: :created, location: board_column_path(@board, @column, format: :json)
    end

    def set_column
      @column = @board.columns.find(params[:id])
    end

    def column_params
      params.expect(column: [ :name, :color ])
    end
end
