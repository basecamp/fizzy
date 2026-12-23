require "test_helper"

class TagsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in_as :kevin
  end

  test "index as JSON" do
    tags = users(:kevin).account.tags.alphabetically

    get tags_path, as: :json
    assert_response :success
    assert_equal tags.count, @response.parsed_body.count
    assert_equal tags.pluck(:title), @response.parsed_body.pluck("title")
  end

  test "a page param that isn't a page number is a bad request" do
    [ "page[]=x", "page[a]=1", "page[a][b]=1" ].each do |query|
      get "#{tags_path(format: :json)}?#{query}"
      assert_response :bad_request, query
    end
  end

  test "index rejects HTML" do
    get tags_path

    assert_response :not_acceptable
  end
end
