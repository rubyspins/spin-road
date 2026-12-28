# road/jwt and road/sqlite in one program that has a server and no threads. A native build of
# that once failed in SelectTransport, which it never uses.
require_relative "../lib/road"
require_relative "../lib/road/jwt"
require_relative "../lib/road/sqlite"
require_relative "../lib/road/server"

class JWTWithSQLite < Road
  SECRET = "0123456789abcdef0123456789abcdef"

  get "/who" do
    begin
      claims = Road::JWT.decode(params["token"].to_s, SECRET)
    rescue Road::JWT::Error
      halt 401, "bad token"
    end
    db = Road::SQLite.new(":memory:")
    db.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)")
    db.exec("INSERT INTO users VALUES (1, 'Ada')")
    user = db.prepare("SELECT name FROM users WHERE id = ?")
    user.bind_int(1, claims["sub"].to_i)
    text(user.step ? user.text(0) : "nobody")
  end
end

if ENV["SERVE"]
  Road::Server.from_env(JWTWithSQLite.handler).run
else
  token = Road::JWT.encode({ "sub" => "1" }, JWTWithSQLite::SECRET)
  ["/who?token=#{token}", "/who?token=#{token}x"].each do |target|
    out = +""
    JWTWithSQLite.handler.respond("GET", target, "", "", out)
    puts out.lines.first.strip, out.split("\r\n\r\n").last
  end
end
