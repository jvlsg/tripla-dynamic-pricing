# Either a value or a failure. Callers branch on success? and failure?,
# and on the error when the result failed.
# The type carries those fields and nothing about how a caller should continue.
class Result
  class WrongSide < StandardError; end

  # What went wrong. The same code is the same error, whatever the message:
  # a caller may replace the message, and a stored failure is rebuilt as a
  # new object. The request id stays on the Failure.
  class Error < Data.define(:code, :message)
    def failure(request_id:, message: self.message)
      error = message.equal?(self.message) ? self : with(message:)
      Result.failure(error:, request_id:)
    end

    def ==(other)
      other.is_a?(self.class) && code == other.code
    end
    alias eql? ==

    def hash
      [self.class, code].hash
    end

    alias === ==
  end

  def self.success(value)
    Success.new(value)
  end

  def self.failure(error:, request_id:)
    Failure.new(error:, request_id:)
  end

  class Success < Result
    attr_reader :value

    def initialize(value)
      @value = value
    end

    def success?
      true
    end

    def failure?
      false
    end

    def error
      raise WrongSide, "Success has no error"
    end

    def code
      raise WrongSide, "Success has no code"
    end

    def message
      raise WrongSide, "Success has no message"
    end

    def request_id
      raise WrongSide, "Success has no request_id"
    end
  end

  class Failure < Result
    attr_reader :error, :request_id

    def initialize(error:, request_id:)
      @error = error
      @request_id = request_id
    end

    def code
      error.code
    end

    def message
      error.message
    end

    def success?
      false
    end

    def failure?
      true
    end

    def value
      raise WrongSide, "Failure has no value"
    end
  end
end
