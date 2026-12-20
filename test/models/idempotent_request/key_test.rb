require "test_helper"

class IdempotentRequest::KeyTest < ActiveSupport::TestCase
  test "a quoted key unescapes to its bare form" do
    assert_equal "k-1", IdempotentRequest::Key.parse(%("k-1")).value
    assert_equal %(a "quoted" key), IdempotentRequest::Key.parse(%("a \\"quoted\\" key")).value
    assert_equal "k-1", IdempotentRequest::Key.parse("k-1").value
  end

  test "keys that aren't 1 to 255 printable ASCII characters are invalid" do
    [ "", %(""), "a b", "k" * 256, %("unterminated), %("bad \\escape"), "café" ].each do |header|
      assert_raises(IdempotentRequest::Key::Invalid, header.inspect) { IdempotentRequest::Key.parse(header) }
    end
  end

  test "a UUIDv7 is dated by its first 48 bits" do
    freeze_time
    minted = 10.minutes.ago.change(usec: 123_000)
    key = IdempotentRequest::Key.new("#{format("%012x", (minted.to_r * 1000).to_i).unpack("a8a4").join("-")}-7abc-8def-0123456789ab")

    assert_equal minted, key.minted_at
  end

  test "a UUIDv7 stamped more than a day ahead is invalid" do
    freeze_time
    stamp = ->(at) { "#{format("%012x", (at.to_r * 1000).to_i).unpack("a8a4").join("-")}-7abc-8def-0123456789ab" }

    assert IdempotentRequest::Key.parse(stamp.(23.hours.from_now))
    assert_raises(IdempotentRequest::Key::Invalid) { IdempotentRequest::Key.parse(stamp.(25.hours.from_now)) }
  end

  test "other keys are undated, and so is a UUIDv7 from too far ahead, though it keeps its stamp" do
    freeze_time
    assert_nil IdempotentRequest::Key.new(SecureRandom.uuid).minted_at
    assert_nil IdempotentRequest::Key.new("k-1").minted_at

    ahead = 10.minutes.from_now.change(usec: 0)
    key = IdempotentRequest::Key.new("#{format("%012x", (ahead.to_r * 1000).to_i).unpack("a8a4").join("-")}-7abc-8def-0123456789ab")
    assert_nil key.minted_at
    assert_equal ahead, key.stamped_at
  end
end
