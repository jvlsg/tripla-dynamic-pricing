require "test_helper"

class CalculationTest < ActiveSupport::TestCase
  setup do
    @combination = Combination.find_by!(hotel: "FloatingPointResort", room: "SingletonRoom", period: "Summer")
    @calculated_at = Time.utc(2026, 11, 29, 9, 0, 0)
  end

  test "a calculation stores the rate, calculated_at, and expires_at five minutes later" do
    calculation = @combination.calculations.create!(
      rate: 15_000,
      calculated_at: @calculated_at,
      expires_at: @calculated_at + 1.hour
    )

    assert_equal 15_000, calculation.reload.rate
    assert_instance_of Integer, calculation.rate
    assert calculation.calculated_at.utc?
    assert_equal @calculated_at, calculation.calculated_at
    assert calculation.expires_at.utc?
    assert_equal @calculated_at + 5.minutes, calculation.expires_at
  end

  test "every accepted rate is its own row" do
    2.times do
      @combination.calculations.create!(rate: 15_000, calculated_at: @calculated_at)
    end

    assert_equal [15_000, 15_000], @combination.calculations.order(:id).pluck(:rate)
  end

  test "the current rate is the newest row whose expires_at is still in the future" do
    older = @combination.calculations.create!(rate: 14_000, calculated_at: @calculated_at)
    newer = @combination.calculations.create!(rate: 15_000, calculated_at: @calculated_at + 2.minutes)

    travel_to(@calculated_at + 4.minutes) do
      assert_equal newer, @combination.current_calculation
    end

    travel_to(older.expires_at) do
      assert_equal newer, @combination.current_calculation
    end

    travel_to(newer.expires_at) do
      assert_nil @combination.current_calculation
    end
  end
end
