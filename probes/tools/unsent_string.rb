# CRuby-only probe: a route that returns a String and sends nothing says so once, by its
# pattern and without the String. Answers that only look like it stay quiet.
require "stringio"
require_relative "../../lib/road"

class UnsentApp < Road
  get("/hello") { "secret" }
  get("/users/:id") { |id| "user #{id}" }
  get("/text") { text "sent" }
  get("/hash") { { ok: true } }
  get("/nil") { nil }
  get("/empty") { "" }
  get("/status") do
    status 204
    "done"
  end
  get("/type") { content_type "text/csv" }
  get("/header") { set_header "x-trace", "abc" }
  get("/cookie") do
    set_cookie "seen", "1"
    "seen"
  end
  get("/redirect") { redirect "/hello" }
end

def warning(path)
  real = $stderr
  $stderr = StringIO.new
  status, _, body = UnsentApp.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => "" })
  "#{status} #{body.join.inspect} #{$stderr.string.empty? ? "quiet" : $stderr.string.chomp}"
ensure
  $stderr = real
end

%w[/hello /hello /users/7 /users/8 /text /hash /nil /empty /status /type /header /cookie /redirect].each { |path| puts "#{path}: #{warning(path)}" }
