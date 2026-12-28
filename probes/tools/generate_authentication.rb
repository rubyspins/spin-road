# frozen_string_literal: true

# road generate authentication, on CRuby (developer command, never goes into an app): dry run,
# refusals that change nothing, both forms (with and without the sign-up page), user edits kept,
# rollback, and the generated tests. bin/cli-check builds the same app natively.
# Paths have spaces; <tmp> is the scratch dir.
require "open3"
require "tmpdir"
require "fileutils"
require "rbconfig"

ROOT = File.expand_path("../..", __dir__)
ROAD = File.join(ROOT, "bin/road")
SPINOFF = Gem.loaded_specs.fetch("spin-off").full_gem_path
TMP = File.realpath(Dir.mktmpdir)
at_exit { FileUtils.remove_entry(TMP) }
GEM_PATHS = (Gem.path + [Gem.default_dir]).uniq.join(File::PATH_SEPARATOR)

def files(app)
  Dir.glob("**/*", base: app).select { |f| File.file?(File.join(app, f)) && !f.start_with?("build/") && f != "Gemfile.lock" }
    .to_h { |f| [f, File.binread(File.join(app, f))] }
end

def run(app, label, *command)
  base = defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h
  env = base.merge("BUNDLE_GEMFILE" => File.join(app, "Gemfile"), "GEM_PATH" => GEM_PATHS, "SPINEL_ROOT" => nil, "ROAD_OFFLINE" => "1",
    "INVENTORY_DB" => nil, "XDG_CACHE_HOME" => File.join(TMP, "no cache"))
  before = files(app)
  input = command.last.is_a?(Hash) ? command.pop.fetch(:input) : ""
  out, status = Open3.capture2e(env, RbConfig.ruby, *command, chdir: app, unsetenv_others: true, stdin_data: input)
  puts "#{label}: exit #{status.exitstatus}, #{files(app) == before ? "nothing" : "files"} changed"
  out.gsub(TMP, "<tmp>").each_line { |line| puts "  #{line.rstrip}" }
end

def generate(app, label, *) = run(app, label, ROAD, "generate", "authentication", *)

def starter(name)
  dir = File.join(TMP, name)
  File.readlines(File.join(ROOT, "examples/starter/FILES"), chomp: true).each do |rel|
    next if rel.empty? || rel.start_with?("#")

    FileUtils.mkdir_p(File.dirname(File.join(dir, rel)))
    FileUtils.cp(File.join(ROOT, "examples/starter", rel), File.join(dir, rel))
  end
  File.write(File.join(dir, "Gemfile"), <<~RUBY)
    gem "spin-road", path: #{ROOT.inspect}
    gem "spin-off", path: #{SPINOFF.inspect}
    gem "sqlite3"
  RUBY
  dir
end

def edit(app, file, from, to)
  path = File.join(app, file)
  File.write(path, File.read(path).sub(from) { to })
end

app = starter("my app")
edit(app, "app.rb", "class InventoryApp < Road\n", "class InventoryApp < Road\n  # user edit\n")

generate app, "help", "--help"
generate app, "unknown flag", "--bogus"
generate app, "dry run", "--dry-run"
FileUtils.mkdir(File.join(app, "models"), mode: 0o555)
generate app, "unwritable directory rolls back"
File.chmod(0o755, File.join(app, "models"))

generate app, "generate"
puts File.read(File.join(app, "app.rb")).lines.grep(/^require|^  (?:# |server_sessions|mount)/)
generate app, "again"
run app, "create-account migrates first", "-rbundler/setup", "server.rb", "create-account", "ada@example.com",
  { input: "correct horse battery\n" }
run app, "create-account, another", "-rbundler/setup", "server.rb", "create-account", "cy@example.com", { input: "correct horse battery\n" }
run app, "create-account, taken", "-rbundler/setup", "server.rb", "create-account", "ADA@example.com", { input: "correct horse battery\n" }
run app, "create-account, short password", "-rbundler/setup", "server.rb", "create-account", "bob@example.com", { input: "short\n" }
run app, "create-account, no address", "-rbundler/setup", "server.rb", "create-account"
run app, "views are compiled", ROAD, "views", "--check"
run app, "tests", ROAD, "test"

after_html = starter("after html")
run after_html, "resource first", ROAD, "generate", "resource", "note", "title:string", "--html"
generate after_html, "without sign-up, after a resource", "--no-sign-up"
puts "one kind of sessions: #{File.read(File.join(after_html, "app.rb")).scan(/^\s*(?:server_)?sessions\b/).length}"
puts "sign-up mentioned: #{files(after_html).any? { |_, text| text.b.include?("sign-up") }}"
run after_html, "tests without sign-up", ROAD, "test"

old = starter("old sessions")
old_lines = "  # Set SESSION_SECRET (>= 32 bytes) in production.\n  sessions secret: ENV.fetch(\"SESSION_SECRET\", " \
            "\"development-only-change-SESSION_SECRET-in-production\")\n\n"
edit(old, "app.rb", "class InventoryApp < Road\n", "class InventoryApp < Road\n#{old_lines}")
generate old, "sessions as Road 0.16 wrote them"
puts "known secret left: #{File.read(File.join(old, "app.rb")).include?("development-only")}"

own = starter("own sessions")
edit(own, "app.rb", "class InventoryApp < Road\n", "class InventoryApp < Road\n  sessions secret: ENV.fetch(\"KEY\")\n")
generate own, "own sessions"
routed = starter("own route")
edit(routed, "app.rb", "class InventoryApp < Road\n", "class InventoryApp < Road\n  get(\"/account\") { text \"mine\" }\n")
generate routed, "own /account route"
no_cli = starter("no cli")
edit(no_cli, "server.rb", /^cli\.default.*\n/, "")
generate no_cli, "server.rb without cli.default"
File.write(File.join(no_cli, "authentication.rb"), "# mine\n")
generate no_cli, "own authentication.rb"
