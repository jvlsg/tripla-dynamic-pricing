# Hotel and room allowlists, plus period, live here instead of the controller.
# Today the values come from the seeded catalog. Later this can call another
# service for the same check.
class CatalogClient
  def initialize(rows: Combination::Catalog.rows)
    @rows = rows
  end

  # An error message when the triple is not in the catalog, otherwise nil.
  def validate(period:, hotel:, room:)
    invalid_period(period) || invalid_hotel_or_room(hotel:, room:)
  end

  private

  def periods
    @periods ||= unique(:period)
  end

  def hotels
    @hotels ||= unique(:hotel)
  end

  def rooms
    @rooms ||= unique(:room)
  end

  def unique(key)
    @rows.map { |row| row[key] }.uniq
  end

  def invalid_period(period)
    return if periods.include?(period)

    "Invalid period. Must be one of: #{periods.join(', ')}"
  end

  # Hotels and rooms can change, so the message does not list the current values.
  def invalid_hotel_or_room(hotel:, room:)
    return "Invalid hotel." unless hotels.include?(hotel)
    return "Invalid room." unless rooms.include?(room)

    nil
  end
end
