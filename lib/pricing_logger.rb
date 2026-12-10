# Request and combination fields shared by a pricing log line.
# The line is still Rails.logger: this identity, then the fields that
# belong only to that event.
class PricingLogger
  def self.for(request_id: nil, combination: nil, **parameters)
    new(identity(request_id:, combination:, parameters:), request_id)
  end

  def initialize(fields, request_id)
    @fields = fields.freeze
    @request_id = request_id
    freeze
  end

  # The row is known. Keep this request and take the combination from it.
  def with(combination:)
    self.class.for(request_id: @request_id, combination:)
  end

  def info(message, **event)
    Rails.logger.info(message, **@fields, **event)
  end

  def warn(message, **event)
    Rails.logger.warn(message, **@fields, **event)
  end

  def error(message, **event)
    Rails.logger.error(message, **@fields, **event)
  end

  class << self
    private

    def identity(request_id:, combination:, parameters:)
      fields = {}
      # The sweep has no request. Leave the key off rather than logging nil.
      fields[:request_id] = request_id unless request_id.nil?
      if combination
        fields[:combination_id] = combination.id
        fields[:period] = combination.period
        fields[:hotel] = combination.hotel
        fields[:room] = combination.room
      else
        # Before a row exists the parameters are the identity, even when blank.
        fields.merge!(parameters.slice(:period, :hotel, :room))
      end
      fields
    end
  end
  private_class_method :new
end
