require "test_helper"
require "json"
require "stringio"

class PricingLoggerTest < ActiveSupport::TestCase
  test "a combination record supplies the request and the row" do
    combination = summer_combination

    entry = log_entry("acquired pricing miss lock") do
      PricingLogger.for(request_id: "req", combination:).info(
        "acquired pricing miss lock",
        attempt: 1,
        token: "tok"
      )
    end

    assert_equal "info", entry["level"]
    assert_equal "acquired pricing miss lock", entry["message"]
    assert_equal(
      {
        "request_id" => "req",
        "combination_id" => combination.id,
        "period" => "Summer",
        "hotel" => "FloatingPointResort",
        "room" => "SingletonRoom",
        "attempt" => 1,
        "token" => "tok"
      },
      entry.fetch("payload")
    )
  end

  test "`with` keeps the request and takes the row" do
    combination = summer_combination

    entry = log_entry("served calculation") do
      PricingLogger.for(request_id: "req", period: nil, hotel: nil, room: nil)
        .with(combination:)
        .info("served calculation")
    end

    assert_equal(
      {
        "request_id" => "req",
        "combination_id" => combination.id,
        "period" => "Summer",
        "hotel" => "FloatingPointResort",
        "room" => "SingletonRoom"
      },
      entry.fetch("payload")
    )
  end

  test "parameters are logged before a row exists, including blanks" do
    entry = log_entry("rejected pricing query") do
      PricingLogger.for(request_id: "req", period: nil, hotel: "", room: "SingletonRoom").info(
        "rejected pricing query",
        code: "missing_parameter"
      )
    end

    assert_equal(
      {
        "request_id" => "req",
        "period" => nil,
        "hotel" => "",
        "room" => "SingletonRoom",
        "code" => "missing_parameter"
      },
      entry.fetch("payload")
    )
    refute entry.fetch("payload").key?("combination_id")
  end

  private

  def summer_combination
    Combination.find_by!(period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom")
  end

  def log_entry(message)
    # Other examples may still have lines queued. Flush them before this appender exists.
    SemanticLogger.flush
    io = StringIO.new
    appender = SemanticLogger.add_appender(io: io, formatter: :json)
    yield
    SemanticLogger.flush

    line = io.string.lines.find { |entry| entry.include?("\"message\":\"#{message}\"") }
    assert line, "no log line for #{message}"
    JSON.parse(line)
  ensure
    SemanticLogger.remove_appender(appender) if appender
  end
end
