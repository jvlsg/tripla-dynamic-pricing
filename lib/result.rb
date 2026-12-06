# Either a value or a failure. Callers branch on success? and failure?.
# The type carries those fields and nothing about how a caller should continue.
class Result
  class WrongSide < StandardError; end

  def self.success(value)
    Success.new(value)
  end

  def self.failure(code:, message:, request_id:)
    Failure.new(code:, message:, request_id:)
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
    attr_reader :code, :message, :request_id

    def initialize(code:, message:, request_id:)
      @code = code
      @message = message
      @request_id = request_id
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
