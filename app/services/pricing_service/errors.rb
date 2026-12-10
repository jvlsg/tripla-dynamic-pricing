# Failures PricingService returns for the query itself. Engine and catalog
# failures stay in their own modules. A spent budget is remapped to
# RATE_PENDING before it leaves this service.
module PricingService::Errors
  MISSING_PARAMETER = Result::Error.new(
    code: "missing_parameter",
    message: "Missing required parameters: period, hotel, and room."
  )
  RATE_PENDING = Result::Error.new(
    code: "rate_pending",
    message: "The service can't request a rate now. Try again later."
  )
  # The waiter gave up without a shared outcome. This is not an Engine timeout:
  # the waiter never called the Engine.
  TIMEOUT = Result::Error.new(
    code: "lock_timeout",
    message: "This room is already being priced, and that attempt did not finish in time."
  )
end
