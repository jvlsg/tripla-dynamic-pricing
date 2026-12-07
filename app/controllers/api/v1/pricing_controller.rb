class Api::V1::PricingController < ApplicationController
  STATUS_BY_CODE = {
    "missing_parameter" => :bad_request,
    "invalid_parameter" => :bad_request,
    "rate_pending" => :service_unavailable,
    "engine_unavailable" => :service_unavailable,
    "engine_timeout" => :gateway_timeout,
    "engine_error" => :bad_gateway
  }.freeze

  # These responses may include the previous Calculation. Parameter errors never do.
  # The field stays on the HTTP body, not on the Result.
  EXPIRED_RATE_CODES = %w[rate_pending engine_unavailable engine_timeout engine_error].freeze

  def index
    service = PricingService.new(
      period: params[:period],
      hotel: params[:hotel],
      room: params[:room],
      request_id: request.request_id
    )
    result = service.call

    if result.success?
      render json: calculation_body(result.value)
    else
      apply_retry_after(result, service)
      render json: error_body(result, service), status: STATUS_BY_CODE.fetch(result.code)
    end
  end

  # Stored Calculations for one Combination. No Engine call, no last_expired_rate.
  def history
    service = PricingHistoryService.new(
      period: params[:period],
      hotel: params[:hotel],
      room: params[:room],
      from: params[:from],
      to: params[:to],
      limit: params[:limit],
      cursor: params[:cursor],
      request_id: request.request_id
    )
    result = service.call

    if result.success?
      render json: history_body(result.value)
    else
      render json: history_error_body(result), status: STATUS_BY_CODE.fetch(result.code)
    end
  end

  private

  # rate_pending waits for the next sweep. engine_unavailable waits out the
  # cool-off still left on the shared breaker. Both are a positive number of seconds.
  def apply_retry_after(failure, service)
    seconds = case failure.code
    when "rate_pending"
      interval = Pricing::Settings.current.refresh_interval_minutes * 60
      interval - (Time.current.to_i % interval)
    when "engine_unavailable"
      service.circuit_breaker_retry_after
    end
    response.set_header("Retry-After", seconds.to_s) if seconds
  end

  def calculation_body(calculation)
    {
      rate: calculation.rate.to_s,
      calculated_at: UtcTimestamp.format(calculation.calculated_at),
      expires_at: UtcTimestamp.format(calculation.expires_at)
    }
  end

  def history_body(page)
    body = {
      calculations: page.calculations.map { |calculation| history_row(calculation) }
    }
    body[:next_cursor] = page.next_cursor if page.next_cursor
    body
  end

  def history_row(calculation)
    {
      rate: calculation.rate.to_s,
      calculated_at: UtcTimestamp.format(calculation.calculated_at)
    }
  end

  def error_body(failure, service)
    body = {
      error: {
        code: failure.code,
        message: failure.message,
        request_id: failure.request_id
      }
    }
    # The key is omitted when no previous Calculation is stored.
    if EXPIRED_RATE_CODES.include?(failure.code)
      calculation = service.last_expired_rate
      body[:last_expired_rate] = calculation_body(calculation) if calculation
    end
    body
  end

  # History never attaches last_expired_rate.
  def history_error_body(failure)
    {
      error: {
        code: failure.code,
        message: failure.message,
        request_id: failure.request_id
      }
    }
  end
end
