# Loofah checks the functions a style attribute calls, not the values inside them, which was enough while
# none took an arbitrary value. Lexxy also allows var(), for its highlight colors, and var() takes one as its
# fallback. Hold nested values to the same rules as the rest: no urls, and only the allowed functions.
module LoofahNestedStyleValues
  def css_property_unsafe?(node)
    super || node[:children].any? { |child| nested_style_value_unsafe?(child) }
  end

  private
    def nested_style_value_unsafe?(node)
      Array.wrap(node[:value]).grep(Hash).any? do |nested|
        css_property_unsafe?(children: [ nested ])
      end
    end
end

Loofah::HTML5::Scrub.singleton_class.prepend LoofahNestedStyleValues
