require "application_system_test_case"

class FilterDropdownTest < ApplicationSystemTestCase
  setup do
    sign_in_as(users(:kevin))
  end

  test "selected items are listed first in every dropdown" do
    accesses(:writebook_kevin).touch(:accessed_at)

    visit cards_url(
      board_ids: [ boards(:private).id ],
      tag_ids: [ tags(:web).id ],
      assignee_ids: [ users(:jz).id ],
      creator_ids: [ users(:jz).id ],
      closer_ids: [ users(:jz).id ]
    )

    assert_options "Private board", [ "Private board", "Writebook" ]
    assert_options "#web", [ "#web", "#mobile" ]
    assert_options "Assigned to JZ", [ "No one", "JZ", "David", "Jason", "Kevin" ]
    assert_options "Added by JZ", [ "JZ", "David", "Jason", "Kevin" ]
    assert_options "Closed by JZ", [ "JZ", "David", "Jason", "Kevin" ]
  end

  test "changing the selection sorts the options again" do
    visit cards_url(assignee_ids: [ users(:kevin).id ])
    assert_options "Assigned to Kevin", [ "No one", "Kevin", "David", "Jason", "JZ" ]

    toggle_option "Assigned to Kevin", "JZ"
    assert_options "Assigned to JZ or Kevin", [ "No one", "JZ", "Kevin", "David", "Jason" ]

    toggle_option "Assigned to JZ or Kevin", "Kevin"
    assert_options "Assigned to JZ", [ "No one", "JZ", "David", "Jason", "Kevin" ]
  end

  private
    def assert_options(label, options)
      within ".quick-filter", text: label do
        assert_equal options, all("[role=checkbox]", visible: :all).map { it["data-multi-selection-combobox-label"] }
      end
    end

    def toggle_option(label, option)
      within ".quick-filter", text: label do
        click_on label
        click_on option
      end
    end
end
