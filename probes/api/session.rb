# Signed cookie sessions and CSRF, driven like a browser: a cookie jar carries the
# session from one request to the next. Cookie values print in full where they hold no
# random token, so CRuby's and the native HMAC must agree byte for byte.
require_relative "../../lib/road/session"
require_relative "support"

SECRET = "0123456789abcdef0123456789abcdef-probe"

class SessionApp < Road
  sessions secret: SECRET

  get "/count" do
    n = (session["n"] || "0").to_i + 1
    session["n"] = n.to_s
    text "count #{n}"
  end

  get "/peek" do
    text "n=#{session["n"].inspect} keys=#{session.keys.sort.join(",")}"
  end

  get "/integer" do
    session["n"] = 7
    text "stored"
  end

  get "/symbol" do
    session[:n] = "7"
    text "stored"
  end

  get "/unset" do
    session["n"] = nil
    text "unset"
  end

  get "/logout" do
    session.clear
    text "bye"
  end

  get "/big" do
    session["blob"] = "x" * 5000
    text "too big"
  end

  get "/plain" do
    text "no session touched"
  end
end

class FormApp < Road
  sessions secret: SECRET, cookie: "form.session", max_age: 3600, secure: true
  csrf_protection

  get "/form" do
    html "<form>#{csrf_tag}</form>"
  end

  post "/save" do
    text "saved"
  end

  delete "/thing" do
    text "deleted"
  end
end

# One request; returns [status line, set-cookie lines, body].
def visit(app, method, target, head = "", body = "")
  q = target.index("?")
  path = q ? target[0, q] : target
  query = q ? target[q + 1, target.length - q - 1] : ""
  raw = app.serve(method, path, query, head, body, +"")
  sep = raw.index("\r\n\r\n")
  lines = raw[0, sep].split("\r\n")
  cookies = []
  lines.each { |line| cookies << line[12, line.length - 12] if line.start_with?("set-cookie: ") }
  [lines[0], cookies, raw[sep + 4, raw.bytesize - sep - 4]]
end

# The name=value part of the first set-cookie line, or nil.
def jar_from(cookies)
  return nil if cookies.empty?
  cookies[0].split(";")[0]
end

def step(label, app, method, target, jar, head = "", body = "")
  headers = jar ? "Cookie: #{jar}" : ""
  headers = headers.empty? ? head : "#{headers}\r\n#{head}" unless head.empty?
  status, cookies, out = visit(app, method, target, headers, body)
  puts "#{label}: #{status} | #{out} | set-cookie: #{cookies.empty? ? "-" : cookies.join(" ~ ")}"
  jar_from(cookies) || jar
end

hmac = OpenSSL::HMAC.hexdigest("SHA256", "Jefe", "what do ya want for nothing?")
puts "RFC 4231 case 2: #{hmac}"
puts "base64url: #{Road.base64url("ab?>~")} #{Road.unbase64url(Road.base64url("ab?>~"))} #{Road.unbase64url("!!").inspect}"
puts "compare: #{Road.secure_compare("abc", "abc")} #{Road.secure_compare("abc", "abd")} #{Road.secure_compare("abc", "ab")}"
begin
  Road::SignedCookies.new("short", "s", nil, false)
rescue ArgumentError => e
  puts "short secret: #{e.message}"
end

jar = nil
jar = step("first visit", SessionApp, "GET", "/count", jar)
jar = step("second visit", SessionApp, "GET", "/count", jar)
jar = step("read only, no cookie written", SessionApp, "GET", "/peek", jar)
step("untouched session", SessionApp, "GET", "/plain", jar)
forged = jar.sub("road.session=", "road.session=x")
step("forged payload reads empty", SessionApp, "GET", "/peek", forged)
step("cut signature reads empty", SessionApp, "GET", "/peek", jar[0, jar.length - 3])
step("no dot reads empty", SessionApp, "GET", "/peek", "road.session=abc")
other = Road::SignedCookies.new("another-secret-another-secret-0123", "road.session", nil, false)
foreign = "road.session=#{other.encode("{\"n\":\"99\"}")}"
step("other secret reads empty", SessionApp, "GET", "/peek", foreign)
mine = Road::SignedCookies.new(SECRET, "road.session", nil, false)
step("non-String value dropped", SessionApp, "GET", "/peek", "road.session=#{mine.encode("{\"n\":7,\"k\":\"v\"}")}")
step("JSON array reads empty", SessionApp, "GET", "/peek", "road.session=#{mine.encode("[1]")}")
step("Integer value answers 500", SessionApp, "GET", "/integer", jar)
step("Symbol key answers 500", SessionApp, "GET", "/symbol", jar)
step("nil removes a value", SessionApp, "GET", "/unset", jar)
begin
  Road.session_json({"n" => 7})
rescue ArgumentError => e
  puts "message: #{e.message}"
end
jar = step("logout deletes cookie", SessionApp, "GET", "/logout", jar)
step("too big answers 500", SessionApp, "GET", "/big", nil)

form_status, form_cookies, form_body = visit(FormApp, "GET", "/form")
token = form_body[/value="([^"]+)"/, 1]
form_jar = jar_from(form_cookies)
puts "form: #{form_status} | token #{token.length} chars | cookie attrs: #{form_cookies[0].split("; ")[1..].join("; ")}"
step("post without token", FormApp, "POST", "/save", form_jar)
step("post with wrong token", FormApp, "POST", "/save", form_jar,
     "Content-Type: application/x-www-form-urlencoded", "_csrf=#{"A" * token.length}")
status, cookies, out = visit(FormApp, "POST", "/save",
                             "Cookie: #{form_jar}\r\nContent-Type: application/x-www-form-urlencoded", "_csrf=#{token}")
puts "post with form token: #{status} | #{out} | new cookie: #{!cookies.empty?}"
status, _, out = visit(FormApp, "DELETE", "/thing", "Cookie: #{form_jar}\r\nX-CSRF-Token: #{token}")
puts "delete with header token: #{status} | #{out}"
step("token without session", FormApp, "POST", "/save", nil, "X-CSRF-Token: #{token}")
puts "get needs no token: #{visit(FormApp, "GET", "/form")[0]}"
status, _, out = visit(FormApp, "HEAD", "/form")
puts "head needs no token: #{status}"
begin
  class NoSessions < Road
    get "/s" do
      text session["a"].to_s
    end
  end
  puts "no store: #{visit(NoSessions, "GET", "/s")[0]}"
end
