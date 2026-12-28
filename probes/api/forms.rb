# Parity probe for road/forms: labels, fields, textareas, selects, checkboxes, CSRF tag
# inclusion, 422 submitted-value preservation, password non-echo, and hostile HTML escaping.
require_relative "../../lib/road"
require_relative "../../lib/road/session"
require_relative "../../lib/road/forms"
require_relative "../../lib/road/testing"

SECRET = "forms-probe-secret-must-be-at-least-32-bytes-long!"

class FormsApp < Road
  sessions secret: SECRET, cookie: "forms.sid"
  csrf_protection

  get "/new" do
    f = form_for(values: { "title" => "", "role" => "member" }, prefix: "post")
    html f.form("/posts") {
      f.field("title", "Title", required: true, maxlength: 120) +
        f.field("body", "Body", type: "textarea", rows: 3) +
        f.select("role", [%w[member Member], %w[org Organizer]]) +
        f.checkbox("agree", value: "yes") +
        f.field("secret", "Password", type: "password") +
        f.submit("Create")
    }
  end

  post "/posts" do
    errors = {}
    errors["title"] = "is required & <bad>" if form["title"].to_s.strip.empty?
    errors["body"] = "too short" if form["body"].to_s.length < 5
    unless errors.empty?
      status 422
      f = form_for(errors:, prefix: "post")
      html f.form("/posts") {
        f.errors_summary +
          f.field("title", "Title", required: true) +
          f.field("body", "Body", type: "textarea", rows: 3) +
          f.select("role", [%w[member Member], %w[org Organizer]]) +
          f.checkbox("agree", value: "yes") +
          f.field("secret", "Password", type: "password") +
          f.submit("Retry")
      }
      halt
    end
    text "ok"
  end

  get "/search" do
    f = form_for(values: { "q" => query["q"].to_s })
    html f.form("/search", method: "get") { f.input("q", type: "search") + f.submit("Go") }
  end
end

client = Road::Testing::Client.new(FormsApp)

# 1. GET form includes CSRF hidden input
r1 = client.get("/new")
cookie = r1.header("set-cookie").split(";", 2).first
csrf = r1.body[/name="_csrf" value="([^"]+)"/, 1]
puts "get /new: status=#{r1.status} has_csrf=#{!csrf.nil? && csrf.length == 43}"
puts "new html: #{r1.body.gsub(csrf, "<CSRF>")}"

# 2. POST with invalid input + hostile XSS payloads -> 422 preserves escaped values, never echoes password
hostile = "q=#{Road.query_component('"><script>alert(1)</script>')}"
body = "_csrf=#{Road.query_component(csrf)}" \
       "&title=" \
       "&body=#{Road.query_component("</textarea><img src=x onerror=1>")}" \
       "&role=org&agree=yes&secret=topsecret123"
r2 = client.request("POST", "/posts",
  headers: { "Cookie" => cookie, "Content-Type" => "application/x-www-form-urlencoded" },
  body:)
puts "post 422: status=#{r2.status} has_password=#{r2.body.include?("topsecret123")} has_raw_tag=#{r2.body.include?("<img")}"
puts "422 html: #{r2.body.gsub(csrf, "<CSRF>")}"

# 3. GET search form omits CSRF token and escapes hostile query value
r3 = client.get("/search?#{hostile}")
puts "get /search: status=#{r3.status} has_csrf=#{r3.body.include?("_csrf")} body=#{r3.body}"

# 4. Direct hostile attribute and value checks
f = Road::Form.new(values: { "x" => '" onclick="evil' }, errors: ["<script>"], csrf_token: 'tok"en')
puts "multipart: #{f.open('/up?a=1&b="2"', multipart: true)}"
puts "escaped input: #{f.input("x", placeholder: 'a"b<c>')}"
puts "summary: #{f.errors_summary}"
begin
  f.input("x", attrs: { "onclick=1" => "bad" })
  puts "bad attr: UNEXPECTED PASS"
rescue ArgumentError => e
  puts "bad attr: #{e.message}"
end
