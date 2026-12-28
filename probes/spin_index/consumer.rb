# frozen_string_literal: true

require "road"
require "road/server"
require "road/cli"

class IndexApp < Road
  get "/hello/:name" do |name|
    text "Hello, #{name}!"
  end
end

status, _, body = IndexApp.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/hello/Ruby" })
puts "#{status} #{body.join}"
status, _, _body = IndexApp.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/missing" })
puts status
puts Road::Server.name
puts Road::CLI.new("index-app").program
