class Api::V1::PricingController < ApplicationController
  STATUS_BY_ERROR = {
    PricingErrors::MISSING_PARAMETER => :bad_request,
    CatalogErrors::INVALID_PARAMETER => :bad_request,
    PricingErrors::RATE_PENDING => :service_unavailable,
    EngineErrors::UNAVAILABLE => :service_unavailable,
    EngineErrors::TIMEOUT => :gateway_timeout,
    EngineErrors::INTERNAL_ERROR => :bad_gateway,
    LockErrors::TIMEOUT => :gateway_timeout
  }.freeze

  # These responses may include the previous Calculation. Parameter errors never do.
  # The field stays on the HTTP body, not on the Result.
  EXPIRED_RATE_ERRORS = [
    PricingErrors::RATE_PENDING,
    EngineErrors::UNAVAILABLE,
    EngineErrors::TIMEOUT,
    EngineErrors::INTERNAL_ERROR,
    LockErrors::TIMEOUT
  ].freeze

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
      render json: error_body(result, service), status: STATUS_BY_ERROR.fetch(result.error)
    end
  end

  private

  # rate_pending waits for the next sweep. engine_unavailable waits out the
  # cool-off still left on the shared breaker, read after that failure is known.
  # lock_timeout waits out the sync timeout. Each is a positive number of seconds.
  def apply_retry_after(failure, service)
    seconds = case failure.error
    when PricingErrors::RATE_PENDING
      interval = Pricing::Settings.current.refresh_interval_minutes * 60
      interval - (Time.current.to_i % interval)
    when EngineErrors::UNAVAILABLE
      service.circuit_breaker_retry_after
    when LockErrors::TIMEOUT
      Pricing::Settings.current.sync_timeout_seconds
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

  def error_body(failure, service)
    body = {
      error: {
        code: failure.code,
        message: failure.message,
        request_id: failure.request_id
      }
    }
    # The key is omitted when no previous Calculation is stored.
    if EXPIRED_RATE_ERRORS.include?(failure.error)
      calculation = service.last_expired_rate
      body[:last_expired_rate] = calculation_body(calculation) if calculation
    end
    body
  end
end
