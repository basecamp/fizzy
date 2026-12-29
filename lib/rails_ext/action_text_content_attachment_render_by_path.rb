# Action Text renders a content attachment's inner content in the formats of the
# request that renders it. The partial only exists as HTML, so a JSON request
# raises ActionView::MissingTemplate. Ask for the HTML partial whatever the
# request's format, as Action Text does for the top-level content.
# Remove once ActionText::Attachables::ContentAttachment#to_html passes `formats: :html`.
module ActionTextContentAttachmentRenderByPath
  def to_html
    @to_html ||= content_instance.render partial: content_instance.to_partial_path, formats: :html, locals: { content: content_instance }
  end
end

ActionText::Attachables::ContentAttachment.prepend ActionTextContentAttachmentRenderByPath
