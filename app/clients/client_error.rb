# A code and the message that goes with it. EngineErrors and CatalogErrors are
# constants of this class. failure builds the Result callers branch on.
class ClientError < Data.define(:code, :message)
  def failure(request_id:, message: self.message)
    Result.failure(code:, message:, request_id:)
  end

  def ===(other)
    other == code
  end
end
