# Failures PricingService returns for the query itself. Engine and catalog
# failures stay in their own modules. A spent budget is remapped to
# RATE_PENDING before it leaves this service.
module PricingErrors
  MISSING_PARAMETER = Result::Error.new(
    code: "missing_parameter",
    message: "Missing required parameters: period, hotel, and room."
  )
  RATE_PENDING = Result::Error.new(
    code: "rate_pending",
    message: "No current rate for this room yet. It is queued for the next refresh."
  )
end
