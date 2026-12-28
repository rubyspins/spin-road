# A service entry that uses Road::CLI, compiled natively and run on CRuby by
# probes/cli/check.rb, which compares stdout, stderr and exit statuses.
require_relative "../../lib/road/cli"
require_relative "../../lib/road/schema_status"

SCHEMA_VERSION = 3

def db_path = ENV.fetch("CLI_PROBE_DB", "")

cli = Road::CLI.new("cli-probe", revision: "r42")

cli.command("serve", "Serve HTTP (a stub here)") do |args|
  $stdout.puts "serving with #{args.length} extra arguments"
  0
end
cli.default("serve")

cli.command("db status", "Compare the database schema with this build") do |args|
  if args.empty?
    Road::SchemaStatus.report(db_path, SCHEMA_VERSION)
  else
    warn "cli-probe: db status takes no arguments"
    2
  end
end

# This app owns its migrations, so it registers db migrate. The migration is synthetic:
# it only records the version.
cli.command("db migrate", "Bring the schema to VERSION (default #{SCHEMA_VERSION})") do |args|
  target = args.empty? ? SCHEMA_VERSION : args[0].to_i
  db = Road::SQLite.new(db_path)
  db.exec(%(CREATE TABLE IF NOT EXISTS "schema_info" ("version" integer DEFAULT (0) NOT NULL)))
  db.exec("DELETE FROM schema_info")
  db.exec("INSERT INTO schema_info (version) VALUES (#{target})")
  db.close
  $stdout.puts "migrated to version #{target}"
  0
end

cli.task("greet", "Print a greeting: greet NAME") do |args|
  if args.length == 1
    $stdout.puts "hello #{args[0]}"
    0
  else
    warn "cli-probe: greet needs exactly one NAME"
    2
  end
end

cli.task("fail", "Exit 1, as a failing task does") do |_args|
  warn "cli-probe: fail failed on purpose"
  1
end

# Routes come from the routing table itself, mounted prefixes included.
class Health < Road
  get "/up" do
    text "ok"
  end
end

class Shop < Road
  get "/" do
    text "home"
  end

  get "/items/:id(int)" do |id|
    text "item #{id}"
  end

  post "/items" do
    status 201
    text "created"
  end

  get "/ping" do
    text "pong"
  end

  head "/ping" do
    status 204
  end

  get "/files/*path" do |path|
    text path
  end

  on "/admin" do
    get "/users/:name" do |name|
      text name
    end
  end

  mount "/ops", Health
end

cli.routes(Shop.router)

# Serves every listed route with sample values, so the listing is checked against
# real requests: a listed route must not answer 404 or 405.
cli.task("routes-check", "Request every listed route") do |_args|
  Road::CLI.route_lines(Shop.router).each do |line|
    method, pattern = line.split(" ", 2)
    pattern = pattern.split(" ").first
    path = pattern.split("/").map do |seg|
      if seg.start_with?(":") && seg.end_with?("(int)")
        "7"
      elsif seg.start_with?(":")
        "ada"
      elsif seg.start_with?("*")
        "a/b.txt"
      else
        seg
      end
    end.join("/")
    path = "/" if path.empty?
    out = +""
    Shop.serve(method, path, "", "", "", out)
    $stdout.puts "#{method} #{path} #{out.split(" ", 3)[1]}"
  end
  0
end

cli.require_env("CLI_PROBE_DB")
cli.check("database") do
  path = db_path
  if path.empty?
    "no database configured"
  elsif !File.file?(path)
    "database file does not exist"
  else
    Road::SchemaStatus.read(path) == SCHEMA_VERSION ? "" : "schema is not at version #{SCHEMA_VERSION}"
  end
end

# Registration mistakes raise at boot, before any command runs.
if ARGV == ["registration"]
  probe = Road::CLI.new("dup")
  probe.task("same", "first") { |_args| 0 }
  %w[task command builtin default check].each do |kind|
    case kind
    when "task" then probe.task("same", "again") { |_args| 0 }
    when "command"
      probe.command("x y", "first") { |_args| 0 }
      probe.command("x y", "again") { |_args| 0 }
    when "builtin" then probe.command("help me", "shadow") { |_args| 0 }
    when "default" then probe.default("absent")
    when "check"
      probe.check("c") { "" }
      probe.check("c") { "" }
    end
    $stdout.puts "#{kind}: accepted"
  rescue ArgumentError => e
    $stdout.puts "#{kind}: #{e.message}"
  end
  exit 0
end

exit cli.run(ARGV)
