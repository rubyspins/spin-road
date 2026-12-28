# frozen_string_literal: true

require "stringio"
require_relative "../../lib/road"

class ProbeApp < Road
  get "/" do
    text "root"
  end

  get "/boom" do
    set_header "x-echo", "set before the error"
    raise ArgumentError, "boom"
  end

  get "/hello/:name" do |name|
    text "Hello, #{name}!"
  end

  get "/greet" do
    q = query
    text "#{q["greeting"] || "Hello"}, #{q["name"] || "world"}!"
  end

  get "/users/:uid/posts/:pid" do |uid, pid|
    text "user=#{uid} post=#{pid}"
  end

  get "/hdr" do
    set_header "x-echo", header("x-token") || "none"
    text "tok=#{header("X-Token") || "none"}"
  end

  post "/echo" do
    text body
  end

  # Static vs :param priority and backtracking
  get "/items/new" do
    text "static:new"
  end

  get "/items/special/edit" do
    text "static:special/edit"
  end

  get "/items/:id" do |id|
    text "param:id=#{id} named=#{req.param("id")}"
  end

  get "/items/:item_id/detail" do |item_id|
    text "param:item_id=#{item_id} named=#{req.param("item_id")}"
  end

  # 4+ parameters (no 3-param cap)
  get "/org/:org/team/:team/repo/:repo/pr/:pr/file/:file" do |_org, _team, _repo, _pr, _file|
    p = params
    text "5p:#{p["org"]}/#{p["team"]}/#{p["repo"]}/#{p["pr"]}/#{p["file"]} named=#{req.param("org")}:#{req.param("file")}"
  end

  # Trailing slash distinction
  get "/trail" do
    text "no-slash"
  end

  get "/trail/" do
    text "with-slash"
  end

  # Trailing *splat catch-all with static sibling
  get "/files/latest" do
    text "latest-file"
  end

  get "/files/*path" do |rest|
    text "splat:#{rest} named=#{req.param("path")}"
  end

  # Form, HTML and JSON helpers; x-echo reports the content type set by the helper.
  post "/form" do
    f = form
    html "<h1>#{Road.h(f["title"])}</h1><p>#{Road.h(f["body"])}</p><i>#{f.size}</i>"
    set_header "x-echo", res["content-type"]
  end

  get "/api/item/:id" do |id|
    json "{\"id\":#{id.to_i},\"name\":\"#{Road.h("a&b")}\"}"
    set_header "x-echo", res["content-type"]
  end
end

def show_serve(label, method, path, query = "", head = "", body = "")
  raw = ProbeApp.serve(method, path, query, head, body, +"")
  sep = raw.index("\r\n\r\n")
  head_part = raw[0, sep]
  body_part = raw[sep + 4, raw.bytesize - sep - 4]
  first_line = head_part[0, head_part.index("\r\n")]
  allow = nil
  head_part.split("\r\n").each do |line|
    allow = line if line.start_with?("allow:", "x-echo:")
  end
  extra = allow ? " [#{allow}]" : ""
  puts "#{label}: #{first_line}#{extra} | #{body_part}"
end

# 14 original cases (must remain unchanged)
show_serve("serve GET /hello/Ada", "GET", "/hello/Ada")
show_serve("serve GET /hello/Grace", "GET", "/hello/Grace")
show_serve("serve GET /missing", "GET", "/missing")
show_serve("serve GET /greet", "GET", "/greet", "greeting=Hi+there%21&name=Alan")
show_serve("serve GET /users/42/posts/7", "GET", "/users/42/posts/7")
show_serve("serve GET /hdr", "GET", "/hdr", "", "Host: localhost\r\nX-Token:  secret-123 ")
show_serve("serve POST /echo", "POST", "/echo", "", "Content-Length: 7", "hi road")
show_serve("serve DELETE /echo", "DELETE", "/echo")

def show_rack(label, env)
  status, headers, parts = ProbeApp.call(env)
  body = +""
  parts.each { |p| body << p }
  extra = if headers["allow"]
            " [allow: #{headers["allow"]}]"
          else
            (headers["x-echo"] ? " [x-echo: #{headers["x-echo"]}]" : "")
          end
  puts "#{label}: #{status}#{extra} | #{body}"
end

show_rack("rack GET /hello/Ada", { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/hello/Ada", "QUERY_STRING" => "" })
show_rack("rack GET /missing", { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/missing", "QUERY_STRING" => "" })
show_rack("rack GET /greet", { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/greet", "QUERY_STRING" => "greeting=Hey&name=Ada" })
show_rack("rack GET /hdr", { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/hdr", "QUERY_STRING" => "", "HTTP_X_TOKEN" => "rack-tok" })
show_rack("rack POST /echo", { "REQUEST_METHOD" => "POST", "PATH_INFO" => "/echo", "QUERY_STRING" => "", "rack.input" => StringIO.new("rack body") })
show_rack("rack DELETE /echo", { "REQUEST_METHOD" => "DELETE", "PATH_INFO" => "/echo", "QUERY_STRING" => "" })

# Segment tree cases: root, 4+ params, static-vs-param priority, backtracking, 404 vs 405, trailing slashes, *splat
show_serve("tree GET /", "GET", "/")
show_serve("tree GET /items/new (static wins)", "GET", "/items/new")
show_serve("tree GET /items/42 (param)", "GET", "/items/42")
show_serve("tree GET /items/new/detail (backtrack deeper)", "GET", "/items/new/detail")
show_serve("tree GET /items/special (backtrack intermediate)", "GET", "/items/special")
show_serve("tree GET /items/special/edit (static deep)", "GET", "/items/special/edit")
show_serve("tree POST /items/new (405 on static)", "POST", "/items/new")
show_serve("tree POST /items/42 (405 on param)", "POST", "/items/42")
show_serve("tree GET /items/42/unknown (404)", "GET", "/items/42/unknown")
show_serve("tree GET 5 params", "GET", "/org/acme/team/core/repo/road/pr/12/file/main.rb")
show_serve("tree GET /trail", "GET", "/trail")
show_serve("tree GET /trail/", "GET", "/trail/")
show_serve("tree GET /hello/ (trailing slash 404)", "GET", "/hello/")
show_serve("tree GET /hello/Ada/ (trailing slash 404)", "GET", "/hello/Ada/")
show_serve("tree GET /files/latest (static over splat)", "GET", "/files/latest")
show_serve("tree GET /files/a/b/c.txt (splat)", "GET", "/files/a/b/c.txt")
show_serve("tree GET /files/ (empty splat)", "GET", "/files/")
show_serve("tree GET /hello/%E6%97%A5 (param decoded)", "GET", "/hello/%E6%97%A5%20a+b%2Fc")
show_serve("tree GET /files/%E6%97%A5/b%20c (splat decoded)", "GET", "/files/%E6%97%A5/b%20c")
show_rack("rack GET bytes", { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/hello/%D1%97".b, "QUERY_STRING" => "".b })
show_rack("rack GET query bytes", { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/greet".b, "QUERY_STRING" => "greeting=Hey&name=Ada".b })
show_rack("rack 5 params", { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/org/g/team/t/repo/r/pr/9/file/a.rb", "QUERY_STRING" => "" })

# Percent-encoded UTF-8 decodes to valid UTF-8 that joins with UTF-8 literals.
show_serve("query GET /greet UTF-8", "GET", "/greet", "greeting=%C3%9Cber&name=caf%C3%A9+%E2%9C%93")

# Helpers: urlencoded form with escaping and UTF-8, raw UTF-8 bytes, empty body, JSON.
show_serve("form POST /form", "POST", "/form", "", "Content-Type: application/x-www-form-urlencoded",
  "title=%3Cscript%3Ealert(1)%3C%2Fscript%3E&body=Tom+%26+%22Jerry%22+%C3%9C+it%27s")
show_serve("form POST /form raw UTF-8", "POST", "/form", "", "", "title=café".b + "&body=&flag")
show_serve("form POST /form empty", "POST", "/form", "", "", "")
show_serve("json GET /api/item/7", "GET", "/api/item/7")
show_rack("rack POST /form",
  { "REQUEST_METHOD" => "POST", "PATH_INFO" => "/form", "QUERY_STRING" => "", "rack.input" => StringIO.new("title=a%3Cb&body=x+y") })
show_serve("serve GET /boom (action raises)", "GET", "/boom")
puts "version: #{Road::VERSION} semver=#{Road::VERSION.match?(/\A\d+\.\d+\.\d+(\.dev(\.\d+\.g\h{12})?|\.pre\d+)?\z/)}"
