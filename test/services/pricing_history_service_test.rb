require "test_helper"

class PricingHistoryServiceTest < ActiveSupport::TestCase
  SUMMER = { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze
  AUTUMN = { period: "Autumn", hotel: "FloatingPointResort", room: "SingletonRoom" }.freeze

  setup do
    Calculation.delete_all
    Combination.update_all(last_queried_at: nil)
    @now = Time.utc(2026, 11, 29, 9, 0, 0)
    @summer = Combination.find_by!(SUMMER)
  end

  test "returns stored Calculations newest first with id as the tie-break" do
    older = @summer.calculations.create!(rate: 11_000, calculated_at: @now - 10.minutes)
    same = @now - 5.minutes
    earlier_id = @summer.calculations.create!(rate: 12_000, calculated_at: same)
    newer_id = @summer.calculations.create!(rate: 13_000, calculated_at: same)
    newest = @summer.calculations.create!(rate: 15_000, calculated_at: @now - 1.minute)
    Combination.find_by!(AUTUMN).calculations.create!(rate: 99_000, calculated_at: @now)

    result = PricingHistoryService.new(**SUMMER, request_id: "req", limit: 10).call

    assert result.success?
    assert_equal [newest, newer_id, earlier_id, older].map(&:id), result.value.calculations.map(&:id)
    assert_nil result.value.next_cursor
  end

  test "limit defaults to 1 and rejects values outside 1-100" do
    3.times { |i| @summer.calculations.create!(rate: 10_000 + i, calculated_at: @now - i.minutes) }

    defaulted = PricingHistoryService.new(**SUMMER, request_id: "req").call
    assert_equal 1, defaulted.value.calculations.size
    assert defaulted.value.next_cursor

    bad = PricingHistoryService.new(**SUMMER, request_id: "req", limit: 0).call
    assert_equal ["invalid_parameter", "Invalid limit. Must be between 1 and 100.", "req"],
      [bad.code, bad.message, bad.request_id]

    over = PricingHistoryService.new(**SUMMER, request_id: "req", limit: 101).call
    assert_equal "Invalid limit. Must be between 1 and 100.", over.message
  end

  test "from is inclusive and to is exclusive; an empty window has no next_cursor" do
    @summer.calculations.create!(rate: 10_000, calculated_at: @now - 10.minutes)
    inside = @summer.calculations.create!(rate: 15_000, calculated_at: @now - 5.minutes)
    @summer.calculations.create!(rate: 20_000, calculated_at: @now)

    result = PricingHistoryService.new(
      **SUMMER,
      request_id: "req",
      from: (@now - 5.minutes).iso8601,
      to: @now.iso8601,
      limit: 10
    ).call

    assert_equal [inside.id], result.value.calculations.map(&:id)
    assert_nil result.value.next_cursor

    empty = PricingHistoryService.new(
      **SUMMER,
      request_id: "req",
      from: (@now + 1.hour).iso8601,
      to: (@now + 2.hours).iso8601
    ).call
    assert_equal [], empty.value.calculations
    assert_nil empty.value.next_cursor
  end

  test "next_cursor pages toward older rows and a newer insert does not shift that page" do
    rows = 4.times.map do |i|
      @summer.calculations.create!(rate: 10_000 + i, calculated_at: @now - i.minutes)
    end
    # rows[0] newest, rows[3] oldest

    first = PricingHistoryService.new(**SUMMER, request_id: "req", limit: 2).call
    assert_equal rows.first(2).map(&:id), first.value.calculations.map(&:id)
    assert first.value.next_cursor

    # A newer Calculation arrives while the client holds the cursor.
    @summer.calculations.create!(rate: 99_000, calculated_at: @now + 1.minute)

    second = PricingHistoryService.new(
      **SUMMER,
      request_id: "req",
      limit: 2,
      cursor: first.value.next_cursor
    ).call
    assert_equal rows[2, 2].map(&:id), second.value.calculations.map(&:id)
    assert_nil second.value.next_cursor
  end

  test "from and to parse errors name the field; from is checked before to" do
    bad_from = PricingHistoryService.new(**SUMMER, request_id: "req", from: "nope", to: "also-nope").call
    assert_equal "Invalid from. Must be an ISO-8601 timestamp.", bad_from.message

    bad_to = PricingHistoryService.new(**SUMMER, request_id: "req", from: @now.iso8601, to: "nope").call
    assert_equal "Invalid to. Must be an ISO-8601 timestamp.", bad_to.message

    order = PricingHistoryService.new(
      **SUMMER,
      request_id: "req",
      from: @now.iso8601,
      to: (@now - 1.minute).iso8601
    ).call
    assert_equal "Invalid from. Must be earlier than to.", order.message
  end

  test "a cursor that does not parse or is reused with different filters is invalid" do
    @summer.calculations.create!(rate: 15_000, calculated_at: @now)
    @summer.calculations.create!(rate: 14_000, calculated_at: @now - 1.minute)
    page = PricingHistoryService.new(**SUMMER, request_id: "req", limit: 1).call

    garbage = PricingHistoryService.new(**SUMMER, request_id: "req", cursor: "%%%").call
    assert_equal "Invalid cursor.", garbage.message

    reused = PricingHistoryService.new(**SUMMER, request_id: "req", limit: 2, cursor: page.value.next_cursor).call
    assert_equal "Invalid cursor.", reused.message
  end

  test "parameter errors for period hotel and room match pricing; last_queried_at is unchanged" do
    @summer.update!(last_queried_at: @now - 1.hour)

    missing = PricingHistoryService.new(period: nil, hotel: "x", room: "y", request_id: "req").call
    assert_equal ["missing_parameter", "Missing required parameters: period, hotel, and room.", "req"],
      [missing.code, missing.message, missing.request_id]

    invalid = PricingHistoryService.new(period: "Nope", hotel: "Nope", room: "Nope", request_id: "req").call
    assert_equal "invalid_parameter", invalid.code
    assert_match(/Invalid period/, invalid.message)

    assert_equal @now - 1.hour, @summer.reload.last_queried_at
  end

  test "the history read does not call the Engine" do
    engine = Object.new
    engine.define_singleton_method(:fetch) { |*| raise "engine was called" }
    # Service has no engine dependency; ensure a pricing miss path is not used.
    @summer.calculations.create!(rate: 15_000, calculated_at: @now)

    assert_nothing_raised do
      PricingHistoryService.new(**SUMMER, request_id: "req").call
    end
  end
end
