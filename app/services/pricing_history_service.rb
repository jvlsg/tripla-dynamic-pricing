require "base64"
require "digest"

# Reads stored Calculations for one Combination. Does not call the Engine and
# does not change last_queried_at.
class PricingHistoryService

  Page = Data.define(:calculations, :next_cursor)

  DEFAULT_LIMIT = 1
  MAX_LIMIT = 100

  def initialize(
    period:, hotel:, room:, request_id:,
    from: nil, to: nil, limit: nil, cursor: nil,
    catalog: CatalogClient.new
  )
    @period = period
    @hotel = hotel
    @room = room
    @from = from
    @to = to
    @limit = limit
    @cursor = cursor
    @request_id = request_id
    @catalog = catalog
  end

  def call
    return complete(missing_parameter) if missing?

    checked = @catalog.validate(period: @period, hotel: @hotel, room: @room, request_id: @request_id)
    return complete(checked) if checked.failure?

    from_time = parse_bound(@from, "from")
    return complete(from_time) if from_time.is_a?(Result::Failure)

    to_time = parse_bound(@to, "to")
    return complete(to_time) if to_time.is_a?(Result::Failure)

    if from_time && to_time && from_time >= to_time
      return complete(invalid("Invalid from. Must be earlier than to."))
    end

    parsed_limit = parse_limit
    return complete(parsed_limit) if parsed_limit.is_a?(Result::Failure)

    decoded = decode_cursor(parsed_limit, from_time, to_time)
    return complete(decoded) if decoded.is_a?(Result::Failure)

    page = load_page(parsed_limit, from_time, to_time, decoded)
    log_read(parsed_limit)
    complete(Result.success(page))
  end

  private

  def missing?
    @period.blank? || @hotel.blank? || @room.blank?
  end

  def missing_parameter
    Result.failure(
      code: "missing_parameter",
      message: "Missing required parameters: period, hotel, and room.",
      request_id: @request_id
    )
  end

  def invalid(message)
    Result.failure(code: "invalid_parameter", message:, request_id: @request_id)
  end

  def parse_bound(raw, field)
    return nil if raw.nil? || raw.to_s.strip.empty?

    Time.iso8601(raw.to_s.strip)
  rescue ArgumentError
    invalid("Invalid #{field}. Must be an ISO-8601 timestamp.")
  end

  def parse_limit
    return DEFAULT_LIMIT if @limit.nil? || @limit.to_s.strip.empty?

    value = Integer(@limit.to_s.strip, 10)
    return value if value.between?(DEFAULT_LIMIT, MAX_LIMIT)

    invalid("Invalid limit. Must be between 1 and 100.")
  rescue ArgumentError
    invalid("Invalid limit. Must be between 1 and 100.")
  end

  def decode_cursor(limit, from_time, to_time)
    return nil if @cursor.nil? || @cursor.to_s.strip.empty?

    payload = JSON.parse(decode64(@cursor))
    expected = fingerprint(limit, from_time, to_time)
    return invalid("Invalid cursor.") unless payload.is_a?(Hash) && payload["f"] == expected

    calculated_at = Time.iso8601(payload.fetch("ca"))
    id = Integer(payload.fetch("id"))
    { calculated_at:, id: }
  rescue ArgumentError, JSON::ParserError, KeyError, TypeError
    invalid("Invalid cursor.")
  end


  def load_page(limit, from_time, to_time, cursor)
    combination = Combination.find_by!(period: @period, hotel: @hotel, room: @room)
    scope = combination.calculations.order(calculated_at: :desc, id: :desc)
    scope = scope.where("calculated_at >= ?", from_time) if from_time
    scope = scope.where("calculated_at < ?", to_time) if to_time
    if cursor
      scope = scope.where(
        "(calculated_at < ?) OR (calculated_at = ? AND id < ?)",
        cursor[:calculated_at],
        cursor[:calculated_at],
        cursor[:id]
      )
    end

    rows = scope.limit(limit + 1).to_a
    next_cursor = nil
    if rows.size > limit
      rows = rows.first(limit)
      last = rows.last
      next_cursor = encode_cursor(last, limit, from_time, to_time)
    end

    Page.new(calculations: rows, next_cursor:)
  end

  def encode_cursor(calculation, limit, from_time, to_time)
    payload = {
      "ca" => calculation.calculated_at.utc.iso8601(6),
      "id" => calculation.id,
      "f" => fingerprint(limit, from_time, to_time)
    }
    Base64.urlsafe_encode64(JSON.generate(payload), padding: false)
  end

  def decode64(raw)
    s = raw.to_s.strip
    s += "=" * ((4 - s.length % 4) % 4)
    Base64.urlsafe_decode64(s)
  end

  def fingerprint(limit, from_time, to_time)
    Digest::SHA256.hexdigest(
      [
        @period,
        @hotel,
        @room,
        from_time&.utc&.iso8601(6),
        to_time&.utc&.iso8601(6),
        limit
      ].join("|")
    )
  end

  def complete(result)
    result
  end

  def log_read(limit)
    Rails.logger.info(
      "pricing history read",
      period: @period,
      hotel: @hotel,
      room: @room,
      limit: limit,
      cursor: @cursor.present?
    )
  end
end

