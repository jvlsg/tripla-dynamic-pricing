# Hotel and room allowlists, plus period, live here instead of the controller.
# Today the values come from the seeded catalog. 
# In the future, this can call another service to get the valid rooms, hotels
class CatalogClient
  def initialize(rows: Combination::Catalog.rows)
    @rows = rows
  end

  # Success when the triple is in the catalog. An allowlist miss is an
  # invalid_parameter Failure carrying this request's id.
  def validate(period:, hotel:, room:, request_id:)
    message = rejection_message(period:, hotel:, room:)
    return Result.success(true) if message.nil?

    CatalogClient::Errors::INVALID_PARAMETER.failure(request_id:, message:)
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

  # Period, then hotel, then room, so a triple that misses more than one
  # allowlist names the fields in that order.
  def rejection_message(period:, hotel:, room:)
    [
      invalid_period(period),
      invalid_hotel(hotel),
      invalid_room(room)
    ].compact.join(" ").presence
  end

  def invalid_period(period)
    return if periods.include?(period)

    CatalogClient::Errors.invalid_period(periods)
  end

  def invalid_hotel(hotel)
    return if hotels.include?(hotel)

    CatalogClient::Errors::INVALID_HOTEL
  end

  def invalid_room(room)
    return if rooms.include?(room)

    CatalogClient::Errors::INVALID_ROOM
  end
end
