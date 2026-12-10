# Failures the Engine client returns. Callers branch on the error.
module EngineClient::Errors
  TIMEOUT = Result::Error.new(
    code: "engine_timeout",
    message: "The pricing model did not respond in time."
  )
  INTERNAL_ERROR = Result::Error.new(
    code: "engine_error",
    message: "The pricing model could not calculate a rate for this request."
  )
  UNAVAILABLE = Result::Error.new(
    code: "engine_unavailable",
    message: "The pricing model is temporarily unavailable, so no new rate was requested."
  )
  # Not an HTTP status. The miss path turns it into rate_pending. The sweep
  # stops the tick. Neither caller counts a send this client refused.
  BUDGET_SPENT = Result::Error.new(
    code: "budget_spent",
    message: "The Engine request budget is spent, so no new rate was requested."
  )
end
