# A Road app with a package that brings C code, built by bin/probe with bin/road-build.
require "road"
require "road/testing"
require "answer"

class AnswerApp < Road
  get("/answer") { text Answer.of(6, 7).to_s }
end

puts Road::Testing::Client.new(AnswerApp).get("/answer").body
