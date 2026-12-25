# Rails main replaced the previewers' `pdf?(content_type)` class method with `ActiveStorage::Blob#pdf?`
# (rails/rails@b8c1a639), but activestorage-hotcell-client 0.6.0's `Mutool.accept?` still calls the class
# method, so checking whether any blob is previewable raises `NoMethodError`. Delete this file once the gem
# calls `blob.pdf?`.
module Fizzy::Saas::HotcellPdfPreviewer
  def accept?(blob)
    blob.pdf?
  end
end

ActiveStorage::HotCell::Client::Previewers::Pdf::Mutool.singleton_class.prepend Fizzy::Saas::HotcellPdfPreviewer
