# road/jwt and road/sqlite in one program that has a server and no threads. A native build of
# that once failed in SelectTransport, which it never uses.
require_relative "../lib/road"
require_relative "../lib/road/jwt"
require_relative "../lib/road/sqlite"
require_relative "../lib/road/server"

class JWTWithSQLite < Road
  SECRET = "0123456789abcdef0123456789abcdef"

  get "/who" do
    claims = Road::JWT.decode(params["token"].to_s, SECRET)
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
  token = Road::JWT.encode({"sub" => "1"}, JWTWithSQLite::SECRET)
  puts JWTWithSQLite.handler.respond("GET", "/who?token=#{token}", "", "").split("\r\n\r\n").last
end
