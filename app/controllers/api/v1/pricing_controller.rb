class Api::V1::PricingController < ApplicationController
  STATUS_BY_ERROR = {
    PricingService::Errors::MISSING_PARAMETER => :bad_request,
    CatalogClient::Errors::INVALID_PARAMETER => :bad_request,
    PricingService::Errors::RATE_PENDING => :service_unavailable,
    EngineClient::Errors::UNAVAILABLE => :service_unavailable,
    EngineClient::Errors::TIMEOUT => :gateway_timeout,
    EngineClient::Errors::INTERNAL_ERROR => :bad_gateway,
    PricingService::MissLock::TIMEOUT => :gateway_timeout
  }.freeze

  
  EXPIRED_RATE_ERRORS = [
    PricingService::Errors::RATE_PENDING,
    EngineClient::Errors::UNAVAILABLE,
    EngineClient::Errors::TIMEOUT,
    EngineClient::Errors::INTERNAL_ERROR,
    PricingService::MissLock::TIMEOUT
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

  # rate_pending waits for the next sweep of the cron job. 
  # engine_unavailable waits out the cool-off still left on the circuit breaker,
  # read after that failure is known.
  # lock_timeout waits out the sync timeout. 
  # Each is a positive number of seconds.
  def apply_retry_after(failure, service)
    seconds = case failure.error
    when PricingService::Errors::RATE_PENDING
      interval = Pricing::Settings.current.refresh_interval_minutes * 60
      interval - (Time.current.to_i % interval)
    when EngineClient::Errors::UNAVAILABLE
      service.circuit_breaker_retry_after
    when PricingService::MissLock::TIMEOUT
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
