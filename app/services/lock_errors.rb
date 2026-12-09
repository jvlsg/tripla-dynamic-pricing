# The waiter gave up without a shared outcome. This is not an Engine timeout:
# the waiter never called the Engine.
module LockErrors
  TIMEOUT = Result::Error.new(
    code: "lock_timeout",
    message: "This room is already being priced, and that attempt did not finish in time."
  )
end
