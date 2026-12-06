require "test_helper"

class CombinationTest < ActiveSupport::TestCase
  test "a new combination starts with last_queried_at null" do
    assert_nil Combination.new.last_queried_at
    assert_equal [nil], Combination.distinct.pluck(:last_queried_at)
  end

  test "a second row with the same hotel, room, and period is rejected" do
    existing = Combination.find_by!(hotel: "FloatingPointResort", room: "SingletonRoom", period: "Summer")
    duplicate = existing.attributes.slice("hotel", "room", "period")

    assert_raises(ActiveRecord::RecordInvalid) do
      Combination.create!(duplicate)
    end

    assert_raises(ActiveRecord::RecordNotUnique) do
      Combination.insert!(duplicate)
    end

    assert_equal 1, Combination.where(duplicate).count
  end

  test "hotel and room are not restricted to the seeded catalog" do
    combination = Combination.create!(
      hotel: "ExternalHotel",
      room: "ExternalRoom",
      period: "Summer"
    )

    assert combination.persisted?
    assert_nil combination.last_queried_at
  end

  test "combinations are unique on hotel, room, and period" do
    index = ActiveRecord::Base.connection.indexes(:combinations).find do |entry|
      entry.columns == %w[hotel room period]
    end

    assert index&.unique
  end
end
