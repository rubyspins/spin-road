require_relative "../../lib/road"

class RoadHelloApp < Road
  get "/hello/:name" do |name|
    text "Hello, #{name}!"
  end

  post "/echo" do
    text body
  end
end

run RoadHelloApp
