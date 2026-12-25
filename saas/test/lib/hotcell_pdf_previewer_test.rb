require "test_helper"

class HotcellPdfPreviewerTest < ActiveSupport::TestCase
  test "the cell's previewers accept PDFs and videos, and decline images and blobs without a content type" do
    { "application/pdf" => true, "video/mp4" => true, "image/png" => false, nil => false }.each do |content_type, previewable|
      blob = ActiveStorage::Blob.new(content_type: content_type)
      assert_equal previewable, cell_previewers.any? { it.accept?(blob) }, content_type.inspect
    end
  end

  private
    def cell_previewers
      root, ENV["HOTCELL_ROOT"] = ENV["HOTCELL_ROOT"], "tmp/hotcell"
      Fizzy::Saas::Cell.active_storage_configuration[:previewers]
    ensure
      ENV["HOTCELL_ROOT"] = root
    end
end
