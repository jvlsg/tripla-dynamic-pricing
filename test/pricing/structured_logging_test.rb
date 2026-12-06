require "test_helper"
require "json"
require "stringio"

class Pricing::StructuredLoggingTest < ActiveSupport::TestCase
  test "a log call is one JSON line" do
    io = StringIO.new
    appender = SemanticLogger.add_appender(io: io, formatter: :json)

    Rails.logger.info("priced", user_id: "usr_x", quote_id: "q_1")
    SemanticLogger.flush

    line = io.string.lines.find { |entry| entry.include?('"priced"') }
    assert_kind_of Hash, JSON.parse(line)
  ensure
    SemanticLogger.remove_appender(appender) if appender
  end
end
