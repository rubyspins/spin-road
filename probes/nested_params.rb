require_relative "../lib/road/nested_params"

params = Road::NestedParams.parse("answers%5Bdisplay%5D=%D0%90%D1%8F&options[]=a&options[]=b&cards[][front]=x&cards[][back]=y&cards[][front]=z")
raise "wrong result" unless params == {
  "answers" => { "display" => "Ая" }, "options" => %w[a b],
  "cards" => [{ "front" => "x", "back" => "y" }, { "front" => "z" }]
}

begin
  Road::NestedParams.parse("group=one&group[id]=2")
  raise "conflicting types accepted"
rescue Road::NestedParams::Invalid
end
puts "nested form fields round-trip"
