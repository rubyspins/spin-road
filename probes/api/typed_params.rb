require_relative "../../lib/road/typed_params"

def expect_typed(label, actual, expected)
  raise "#{label}: expected #{expected.inspect}, got #{actual.inspect}" unless actual == expected

  puts "#{label}: #{actual.inspect}"
end

def check_integer(label, input)
  Road::TypedParams.new({ "duration" => input }).integer("duration", default: 25)
rescue Road::TypedParams::Invalid => e
  expect_typed(label, e.field, "duration")
  expect_typed("message", e.message, "invalid parameter: duration")
  "invalid"
end

missing = Road::TypedParams.new({})
expect_typed("missing integer", missing.integer("duration"), nil)
expect_typed("integer default", missing.integer("duration", default: 25), 25)
expect_typed("boolean default", missing.boolean("ranked", default: false), false)
expect_typed("zero", check_integer("zero", "0"), 0)
expect_typed("positive sign and zeros", check_integer("positive sign and zeros", "+00000000000000000000042"), 42)
expect_typed("negative", check_integer("negative", "-42"), -42)
expect_typed("maximum", check_integer("maximum", "999999999999999999"), 999_999_999_999_999_999)
expect_typed("minimum", check_integer("minimum", "-999999999999999999"), -999_999_999_999_999_999)
expect_typed("positive overflow", check_integer("positive overflow", "1000000000000000000"), "invalid")
expect_typed("negative overflow", check_integer("negative overflow", "-1000000000000000000"), "invalid")
expect_typed("empty", check_integer("empty", ""), "invalid")
expect_typed("sign only", check_integer("sign only", "-"), "invalid")
expect_typed("trailing junk", check_integer("trailing junk", "2kg"), "invalid")
expect_typed("whitespace", check_integer("whitespace", " 2"), "invalid")
expect_typed("non-UTF-8 input", check_integer("non-UTF-8 input", "\xFF"), "invalid")
expect_typed("array", check_integer("array", ["42"]), "invalid")
expect_typed("present nil", check_integer("present nil", nil), "invalid")

flags = Road::TypedParams.new({ "true" => "true", "false" => "false", "one" => "1", "zero" => "0" })
expect_typed("true", flags.boolean("true"), true)
expect_typed("false", flags.boolean("false", default: true), false)
expect_typed("one", flags.boolean("one"), true)
expect_typed("zero flag", flags.boolean("zero"), false)

class TypedParamsApp < Road
  get "/matches/:id(int)" do |id|
    matches(id)
  end

  post "/matches/:id(int)" do |id|
    matches(id)
  end

  def self.matches(id)
    inputs = Road::TypedParams.new(params)
    duration = inputs.integer("duration", min: 0, max: 120)
    ranked = inputs.boolean("ranked")
    text "#{id + 1}:#{duration}:#{ranked}:#{params["id"]}:#{params["duration"]}:#{params["ranked"]}"
  rescue Road::TypedParams::Invalid => e
    status 422
    text e.message
  end
end

def expect_match(label, method, query, body, status, expected)
  result = TypedParamsApp.serve(method, "/matches/007", query, "Content-Type: application/x-www-form-urlencoded", body, +"")
  head, actual = result.split("\r\n\r\n", 2)
  expect_typed("#{label} status", head.split(" ")[1], status)
  expect_typed(label, actual, expected)
end

expect_match("query", "GET", "id=9&duration=3&duration=120&ranked=false", "", "200", "8:120:false:007:120:false")
expect_match("form", "POST", "duration=5&ranked=true", "id=9&duration=3&duration=120&ranked=false", "200", "8:120:false:007:120:false")
expect_match("lower bound", "GET", "duration=0&ranked=0", "", "200", "8:0:false:007:0:0")
expect_match("below bound", "GET", "duration=-1", "", "422", "invalid parameter: duration")
expect_match("above bound", "GET", "duration=121", "", "422", "invalid parameter: duration")
expect_match("unknown flag", "GET", "duration=10&ranked=yes", "", "422", "invalid parameter: ranked")
expect_match("empty flag", "GET", "duration=10&ranked=", "", "422", "invalid parameter: ranked")
