module Answer
  ffi_func :answer_of, [:int, :int], :int

  def self.of(a, b) = Answer.answer_of(a, b)
end
