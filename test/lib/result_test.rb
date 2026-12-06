require "test_helper"

class ResultTest < ActiveSupport::TestCase
  test "a success holds its value and reading a failure field raises" do
    result = Result.success(["12000"])

    assert_kind_of Result, result
    assert_equal true, result.success?
    assert_equal false, result.failure?
    assert_equal ["12000"], result.value
    assert_raises(Result::WrongSide) { result.code }
    assert_raises(Result::WrongSide) { result.message }
    assert_raises(Result::WrongSide) { result.request_id }
  end

  test "a failure holds code, message, and request id and reading value raises" do
    result = Result.failure(code: "unavailable", message: "no rate", request_id: "req-1")

    assert_kind_of Result, result
    assert_equal true, result.failure?
    assert_equal false, result.success?
    assert_equal "unavailable", result.code
    assert_equal "no rate", result.message
    assert_equal "req-1", result.request_id
    assert_raises(Result::WrongSide) { result.value }
  end

  test "a caller with no request stores a nil request id" do
    result = Result.failure(code: "unavailable", message: "no rate", request_id: nil)

    assert_nil result.request_id
  end

  test "the type depends on no gem and does not rescue, bind, or name pricing errors" do
    source = Rails.root.join("lib/result.rb").read

    refute_match(/^\s*(require|gem)\b/, source)
    refute_match(/\brescue\b/, source)
    refute_match(/\bbind\b/, source)
    refute_match(/invalid_parameter|missing_parameter|engine_error|engine_timeout|engine_unavailable|rate_pending/, source)
  end
end
