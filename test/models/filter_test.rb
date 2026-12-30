require "test_helper"

class FilterTest < ActiveSupport::TestCase
  setup do
    Current.session = sessions(:david)
  end

  test "cards" do
    @new_board = Board.create! name: "Inaccessible Board", creator: users(:david)
    @new_card = @new_board.cards.create!(status: "published")

    cards(:layout).comments.create!(body: "I hate haggis")
    cards(:logo).comments.create!(body: "I love haggis")

    assert_not_includes users(:kevin).filters.new.cards, @new_card

    filter = users(:david).filters.new creator_ids: [ users(:david).id ], tag_ids: [ tags(:mobile).id ]
    assert_equal [ cards(:layout) ], filter.cards

    filter = users(:david).filters.new assignment_status: "unassigned", board_ids: [ @new_board.id ]
    assert_equal [ @new_card ], filter.cards

    filter = users(:david).filters.new indexed_by: "closed"
    assert_equal [ cards(:shipping) ], filter.cards

    filter = users(:david).filters.new indexed_by: "maybe", board_ids: [ boards(:writebook).id ]
    assert_equal [ cards(:buy_domain) ], filter.cards

    cards(:shipping).postpone
    filter = users(:david).filters.new indexed_by: "not_now"
    assert_includes filter.cards, cards(:shipping)

    filter = users(:david).filters.new card_ids: [ cards(:logo, :layout).collect(&:id) ]
    assert_equal [ cards(:logo), cards(:layout) ], filter.cards
  end

  test "cards have every selected tag" do
    assert_equal cards(:logo, :layout).to_set, filter_cards(tag_ids: [ tags(:web).id ])
    assert_equal [ cards(:layout) ].to_set, filter_cards(tag_ids: [ tags(:web).id, tags(:mobile).id ])
    assert_empty filter_cards(tag_ids: [ tags(:web).id, tags(:mobile).id, accounts("37s").tags.create!(title: "zebra").id ])
  end

  test "cards have any selected assignee and every selected tag" do
    assignee_ids = [ users(:jz).id, users(:kevin).id ]
    cards(:text).assignments.create!(assignee: users(:kevin), assigner: users(:david))

    assert_equal cards(:logo, :layout, :text).to_set, filter_cards(assignee_ids: assignee_ids)
    assert_equal cards(:layout, :text).to_set, filter_cards(assignee_ids: assignee_ids, tag_ids: [ tags(:mobile).id ])
    assert_equal [ cards(:layout) ].to_set, filter_cards(assignee_ids: assignee_ids, tag_ids: [ tags(:mobile).id, tags(:web).id ])
  end

  test "can't see cards in boards that aren't accessible" do
    boards(:writebook).update! all_access: false
    boards(:writebook).accesses.revoke_from users(:david)

    assert_empty users(:david).filters.new(board_ids: [ boards(:writebook).id ]).cards
  end

  test "can't see boards that aren't accessible" do
    boards(:writebook).update! all_access: false
    boards(:writebook).accesses.revoke_from users(:david)

    assert_empty users(:david).filters.new(board_ids: [ boards(:writebook).id ]).boards
  end

  test "board-scoped cards never leak cards from an inaccessible board in the same account" do
    inaccessible_card = boards(:private).cards.create!(status: "published", creator: users(:kevin))

    filter = users(:david).filters.new(board_ids: [ boards(:private).id, boards(:writebook).id ])

    assert_not_includes filter.cards, inaccessible_card
    filter.cards.each { |card| assert_includes users(:david).boards, card.board }
  end

  test "remembering equivalent filters" do
    assert_difference "Filter.count", +1 do
      filter = users(:david).filters.remember(sorted_by: "latest", assignment_status: "unassigned", tag_ids: [ tags(:mobile).id ])

      assert_changes "filter.reload.updated_at" do
        assert_equal filter, users(:david).filters.remember(tag_ids: [ tags(:mobile).id ], assignment_status: "unassigned")
      end
    end
  end

  test "remembering equivalent filters for different users" do
    assert_difference "Filter.count", +2 do
      users(:david).filters.remember(assignment_status: "unassigned", tag_ids: [ tags(:mobile).id ])
      users(:kevin).filters.remember(assignment_status: "unassigned", tag_ids: [ tags(:mobile).id ])
    end
  end

  test "turning into params" do
    filter = users(:david).filters.new sorted_by: "latest", tag_ids: "", assignee_ids: [ users(:jz).id ], board_ids: [ boards(:writebook).id ]
    expected = { assignee_ids: [ users(:jz).id ], board_ids: [ boards(:writebook).id ] }
    assert_equal expected, filter.as_params
  end

  test "cacheability" do
    assert_not filters(:jz_assignments).cacheable?
    assert users(:david).filters.create!(board_ids: [ boards(:writebook).id ]).cacheable?
  end

  test "terms" do
    assert_equal [], users(:david).filters.new.terms
    assert_equal [ "haggis" ], users(:david).filters.new(terms: [ "haggis" ]).terms
  end

  test "resource removal" do
    filter = users(:david).filters.create! tag_ids: [ tags(:mobile).id ], board_ids: [ boards(:writebook).id ]

    assert_includes filter.as_params[:tag_ids], tags(:mobile).id
    assert_includes filter.tags, tags(:mobile)
    assert_includes filter.as_params[:board_ids], boards(:writebook).id
    assert_includes filter.boards, boards(:writebook)

    assert_changes "filter.reload.updated_at" do
      tags(:mobile).destroy!
    end
    assert_nil Filter.find(filter.id).as_params[:tag_ids]

    assert_changes "Filter.exists?(filter.id)" do
      boards(:writebook).destroy!
    end
  end

  test "duplicate filters are removed after a resource is destroyed" do
    users(:david).filters.create! tag_ids: [ tags(:mobile).id ], board_ids: [ boards(:writebook).id ]
    users(:david).filters.create! tag_ids: [ tags(:mobile).id, tags(:web).id ], board_ids: [ boards(:writebook).id ]

    assert_difference "Filter.count", -1 do
      tags(:web).destroy!
    end
  end

  test "summary" do
    assert_equal "Newest, #mobile, and assigned to JZ", filters(:jz_assignments).summary

    filters(:jz_assignments).update!(assignees: users(:jz, :kevin), tags: tags(:mobile, :web))
    assert_equal "Newest, #mobile and #web, and assigned to JZ or Kevin", filters(:jz_assignments).summary

    filters(:jz_assignments).update!(assignees: [], tags: [], boards: [ boards(:writebook) ])
    assert_equal "Newest", filters(:jz_assignments).summary

    filters(:jz_assignments).update!(indexed_by: "stalled", sorted_by: "latest")
    assert_equal "Stalled", filters(:jz_assignments).summary
  end

  test "get a clone with some changed params" do
    seed_filter = users(:david).filters.new indexed_by: "all", terms: [ "haggis" ]
    filter = seed_filter.with(indexed_by: "closed")

    assert filter.indexed_by.closed?
    assert_equal [ "haggis" ], filter.terms
  end

  test "creation window" do
    filter = users(:david).filters.new creation: "this week"

    cards(:logo).update_columns created_at: 2.weeks.ago
    assert_not_includes filter.cards, cards(:logo)

    cards(:logo).update_columns created_at: Time.current
    assert_includes filter.cards, cards(:logo)
  end

  test "closure window" do
    filter = users(:david).filters.new closure: "this week"

    cards(:shipping).closure.update_columns created_at: 2.weeks.ago
    assert_not_includes filter.cards, cards(:shipping)

    cards(:shipping).closure.update_columns created_at: Time.current
    assert_includes filter.cards, cards(:shipping)
  end

  test "completed by" do
    cards(:shipping).closure.update_columns user_id: users(:david).id

    filter = users(:david).filters.new closer_ids: [ users(:david).id ]
    assert_includes filter.cards, cards(:shipping)

    filter = users(:david).filters.new closer_ids: [ users(:jz).id ]
    assert_not_includes filter.cards, cards(:shipping)

    cards(:shipping).closure.update_columns user_id: users(:jz).id

    filter = users(:david).filters.new closer_ids: [ users(:jz).id ]
    assert_includes filter.cards, cards(:shipping)
  end

  test "check if a filter is used" do
    assert users(:david).filters.new(creator_ids: [ users(:david).id ]).used?
    assert_not users(:david).filters.new.used?

    assert users(:david).filters.new(board_ids: [ boards(:writebook).id ]).used?
    assert_not users(:david).filters.new(board_ids: [ boards(:writebook).id ]).used?(ignore_boards: true)
  end

  test "column ids filter cards by workflow columns" do
    assert_equal [ cards(:text) ], users(:david).filters.new(column_ids: [ columns(:writebook_in_progress).id ]).cards.to_a
    assert_equal [ cards(:logo), cards(:layout) ].sort_by(&:id), users(:david).filters.new(column_ids: [ columns(:writebook_triage).id ]).cards.to_a.sort_by(&:id)
  end

  test "column ids are ORed together" do
    filter = users(:david).filters.new(column_ids: [ columns(:writebook_triage).id, columns(:writebook_in_progress).id ])

    assert_equal [ cards(:logo), cards(:layout), cards(:text) ].sort_by(&:id), filter.cards.to_a.sort_by(&:id)
  end

  test "board titles are scoped to creator's account" do
    # Give mike (initech) access to the board in his account
    boards(:miltons_wish_list).accesses.grant_to(users(:mike))
    assert_equal 1, users(:mike).boards.count

    # Filter with no boards selected should show the single board name from mike's account
    filter = users(:mike).filters.new(creator: users(:mike))
    assert_equal [ "Milton's Wish List" ], filter.board_titles

    # Should NOT leak board names from other accounts (37s has multiple boards)
    assert Board.where.not(account: accounts(:initech)).exists?
    assert_not_includes filter.board_titles, "Writebook"
    assert_not_includes filter.board_titles, "Private board"
  end

  private
    def filter_cards(**params)
      users(:david).filters.new(params).cards.to_set
    end
end
