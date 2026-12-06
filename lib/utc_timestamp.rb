# UTC ISO-8601, the form this API uses for timestamps.
module UtcTimestamp
  def self.format(time)
    time.utc.iso8601
  end
end
