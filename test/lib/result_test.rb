require "test_helper"

class ResultTest < ActiveSupport::TestCase
  test "a success holds its value and reading a failure field raises" do
    result = Result.success(["12000"])

    assert_kind_of Result, result
    assert_equal true, result.success?
    assert_equal false, result.failure?
    assert_equal ["12000"], result.value
    assert_raises(Result::WrongSide) { result.error }
    assert_raises(Result::WrongSide) { result.code }
    assert_raises(Result::WrongSide) { result.message }
    assert_raises(Result::WrongSide) { result.request_id }
  end

  test "a failure holds the error and request id and reading value raises" do
    error = Result::Error.new(code: "unavailable", message: "no rate")
    result = error.failure(request_id: "req-1")

    assert_kind_of Result, result
    assert_equal true, result.failure?
    assert_equal false, result.success?
    assert_same error, result.error
    assert_equal "unavailable", result.code
    assert_equal "no rate", result.message
    assert_equal "req-1", result.request_id
    assert_raises(Result::WrongSide) { result.value }
  end

  test "a caller with no request stores a nil request id" do
    error = Result::Error.new(code: "unavailable", message: "no rate")
    result = Result.failure(error:, request_id: nil)

    assert_nil result.request_id
    assert_same error, result.error
  end

  test "the same code is the same error when the message was replaced" do
    error = Result::Error.new(code: "unavailable", message: "no rate")
    replaced = error.failure(request_id: "req-1", message: "other")
    other = Result::Error.new(code: "closed", message: "no rate")

    assert_equal error, replaced.error
    refute_same error, replaced.error
    refute_equal error, other

    found = case replaced.error
    when error
      "matched"
    else
      "missed"
    end
    assert_equal "matched", found

    table = { error => :status }
    assert_equal :status, table[replaced.error]
    assert_nil table[other]
  end

  test "the type depends on no gem and does not rescue, bind, or name pricing errors" do
    source = Rails.root.join("lib/result.rb").read

    refute_match(/^\s*(require|gem)\b/, source)
    refute_match(/\brescue\b/, source)
    refute_match(/\bbind\b/, source)
    refute_match(/invalid_parameter|missing_parameter|engine_error|engine_timeout|engine_unavailable|rate_pending/, source)
  end
end
