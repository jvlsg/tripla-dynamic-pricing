class Api::V1::PricingController < ApplicationController
  STATUS_BY_CODE = {
    "missing_parameter" => :bad_request,
    "invalid_parameter" => :bad_request,
    "rate_pending" => :service_unavailable,
    "engine_timeout" => :gateway_timeout,
    "engine_error" => :bad_gateway
  }.freeze

  # These responses may include the previous Calculation. Parameter errors never do.
  # The field stays on the HTTP body, not on the Result.
  EXPIRED_RATE_CODES = %w[rate_pending engine_timeout engine_error].freeze

  def index
    result = PricingService.new(
      period: params[:period],
      hotel: params[:hotel],
      room: params[:room],
      request_id: request.request_id
    ).call

    if result.success?
      render json: calculation_body(result.value)
    else
      apply_retry_after(result)
      render json: error_body(result), status: STATUS_BY_CODE.fetch(result.code)
    end
  end

  private

  # Seconds until the next sweep. Positive, and never above the refresh interval.
  # On an interval boundary the next sweep is one full interval away.
  def apply_retry_after(failure)
    return unless failure.code == "rate_pending"

    interval = Pricing::Settings.current.refresh_interval_seconds
    remaining = interval - (Time.current.to_i % interval)
    response.set_header("Retry-After", remaining.to_s)
  end

  def calculation_body(calculation)
    {
      rate: calculation.rate.to_s,
      calculated_at: UtcTimestamp.format(calculation.calculated_at),
      expires_at: UtcTimestamp.format(calculation.expires_at)
    }
  end

  def error_body(failure)
    body = {
      error: {
        code: failure.code,
        message: failure.message,
        request_id: failure.request_id
      }
    }
    expired = last_expired_rate(failure.code)
    body[:last_expired_rate] = expired if expired
    body
  end

  # Newest stored row that is no longer current. The key is omitted when none exists.
  def last_expired_rate(code)
    return unless EXPIRED_RATE_CODES.include?(code)

    combination = Combination.find_by(period: params[:period], hotel: params[:hotel], room: params[:room])
    return if combination.nil?

    calculation = combination.calculations
      .where(expires_at: ..Time.current)
      .order(calculated_at: :desc, id: :desc)
      .first
    return if calculation.nil?

    calculation_body(calculation)
  end
end
