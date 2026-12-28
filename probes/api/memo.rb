# memo(:key) { ... }: the block runs once per request (nil and false kept too), a new
# request starts empty, a failed request leaves nothing behind, and a nested call has
# its own memo while the outer one keeps its values.
require_relative "../../lib/road"
require_relative "support"

class MemoApp < Road
  @lookups = 0

  class << self
    attr_accessor :lookups

    def user_id
      memo(:user_id) do
        MemoApp.lookups += 1
        query["id"].to_s.to_i
      end
    end
  end

  before { user_id }

  get "/me" do
    first = user_id
    text "id=#{first} again=#{user_id} lookups=#{MemoApp.lookups}"
  end

  get "/kinds" do
    none = memo(:none) do
      MemoApp.lookups += 1
      nil
    end
    no = memo(:no) do
      MemoApp.lookups += 1
      false
    end
    list = memo("list") { [1, 2] }
    list << 3
    text "none=#{memo(:none) { 1 }.inspect} no=#{memo(:no) { true }.inspect} list=#{memo("list") { [] }.inspect} " \
         "first=#{none.inspect},#{no.inspect} lookups=#{MemoApp.lookups}"
  end

  get "/boom" do
    memo(:left) { "over" }
    raise "boom"
  end

  get "/left" do
    text "left=#{memo(:left) { "fresh" }}"
  end

  get "/nested" do
    outer = memo(:who) { "outer" }
    inner = MemoApp.serve("GET", "/inner", "", "", "", +"")
    text "outer=#{outer} after=#{memo(:who) { "lost" }} inner=#{inner[inner.index("\r\n\r\n") + 4, 40]}"
  end

  get "/inner" do
    text memo(:who) { "inner" }
  end
end

show MemoApp, "once per request", "GET", "/me?id=7"
show MemoApp, "next request looks up again", "GET", "/me?id=8"
show MemoApp, "nil, false and objects", "GET", "/kinds"
show MemoApp, "failed request", "GET", "/boom"
show MemoApp, "nothing left over", "GET", "/left"
show MemoApp, "nested call", "GET", "/nested"
