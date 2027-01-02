# road verify on CRuby (developer command, never goes into an app): what it says and its exit
# status for a good app and for each thing that can be wrong. bin/cli-check runs it natively.
# <tmp> is the scratch dir.
require "json"
require_relative "../../lib/road/version"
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
  Dir.glob("**/*", File::FNM_DOTMATCH, base: app).select { |f| File.file?(File.join(app, f)) && !f.start_with?("build/") && f != "Gemfile.lock" }
    .to_h { |f| [f, File.binread(File.join(app, f))] }
end

def run(app, label, *command, env: {})
  base = defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h
  env = base.merge("BUNDLE_GEMFILE" => File.join(app, "Gemfile"), "GEM_PATH" => GEM_PATHS, "SPINEL_ROOT" => nil, "ROAD_OFFLINE" => "1",
    "INVENTORY_DB" => nil, "XDG_CACHE_HOME" => File.join(TMP, "no cache")).merge(env)
  before = files(app)
  out, status = Open3.capture2e(env, RbConfig.ruby, *command, chdir: app, unsetenv_others: true)
  puts "#{label}: exit #{status.exitstatus}, #{files(app) == before ? "nothing" : "files"} changed"
  out.gsub(TMP, "<tmp>").gsub(/\b\h{12}\b/, "<commit>").gsub(Road::VERSION, "<version>").each_line { |line| puts "  #{line.rstrip}" }
end

def generate(app, label, what = "password-reset", *, **) = run(app, label, ROAD, "generate", what, *, **)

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

def verify(app, label, *, **) = run(app, label, ROAD, "verify", "--ruby-only", *, **)

# Changes a file, verifies, and puts it back.
def broken(app, label, file, *, **)
  path = File.join(app, file)
  before = File.exist?(path) ? File.read(path) : nil
  yield path
  verify(app, label, *, **)
ensure
  before ? File.write(path, before) : FileUtils.rm_f(path)
end

app = starter("app")
FileUtils.mkdir_p(File.join(app, "views"))
File.write(File.join(app, "views/hello.erb"), "<p>Hello</p>\n")
run app, "views", ROAD, "views"
generate app, "model", "resource", "note", "title:string"

mine = File.join(app, "mine.sqlite3")
File.write(mine, "my records")
verify app, "a good app", env: { "INVENTORY_DB" => mine }
others = File.exist?(File.join(app, "inventory.sqlite3"))
puts "  my database: #{File.read(mine) == "my records" ? "kept" : "LOST"}, #{others ? "and made one" : "made no other"}"
File.delete(mine)
run app, "natively without a compiler", ROAD, "verify"
run app, "a compiler of another version", ROAD, "verify", env: { "SPINEL_ROOT" => ROOT }

migration = "db/migrations/003_add_color.rb"
File.write(File.join(app, migration), "Spinoff.migration(3) { |schema| schema.add_column(:notes, :color, :string) }\n")
verify app, "a migration that is not listed"
File.write(File.join(app, "db/migrations.rb"), "require_relative \"migrations/003_add_color\"\n", mode: "a")
verify app, "repaired as it says, the model is behind"
edit app, "models/note.rb", "  column :title", "  column :color, :string\n  column :title"
verify app, "and repaired"
broken(app, "a migration that fails", migration) do |path|
  File.write(path, "Spinoff.migration(3) { |schema| schema.add_column(:nothing, :color, :string) }\n")
end

broken(app, "a stale view", "views/hello.erb") { |path| File.write(path, "<p>Hi</p>\n") }
broken(app, "a value in SQL text", "models/search.rb") do |path|
  File.write(path, <<~'RUBY')
    def search(db, name) = db.fetch_all("SELECT * FROM notes WHERE title = '#{name}'", [])
    def sorted(db, by) = db[:notes].where("#{by} > 1")
  RUBY
end
broken(app, "a missing gem", "Gemfile") { |path| File.write(path, "gem \"road-no-such-gem\"\n", mode: "a") }
broken(app, "a failing test", "test/more_test.rb") do |path|
  File.write(path, "puts \"FAIL sum: 3 (expected 4)\"\nputs \"1 checks failed\"\nexit 1\n")
end
broken(app, "a test that breaks", "test/more_test.rb") { |path| File.write(path, "raise \"no luck\"\n") }
broken(app, "a test that hangs", "test/more_test.rb", "--timeout", "8") { |path| File.write(path, "sleep\n") }
broken(app, "a bin/check that leaves tests out", "bin/check") { |path| File.write(path, "echo all good\n") }
FileUtils.mv(File.join(app, "test"), File.join(app, "tests"))
verify app, "no tests"
FileUtils.mv(File.join(app, "tests"), File.join(app, "test"))

# A compiler that says how long road-build gives it, in an app with one test.
fake = File.join(TMP, "spinel")
FileUtils.mkdir_p([File.join(fake, "bin"), File.join(TMP, "path")])
File.write(File.join(TMP, "path/git"), "#!/bin/sh\necho #{Road::SPINEL}\n")
File.write(File.join(fake, "bin/spinel"), <<~SH)
  #!/bin/sh
  if [ "$1" = "--version" ]; then echo "spinel #{Road::SPINEL[0, 12]}"; exit 0; fi
  echo "$ROAD_BUILD_TIMEOUT" > #{TMP}/limit
  if [ -n "$SLOW" ]; then sleep 60 & echo $! > #{TMP}/compiler; wait; fi
  while [ $# -gt 1 ]; do if [ "$1" = "-o" ]; then printf '#!/bin/sh\\n' > "$2"; chmod +x "$2"; fi; shift; done
SH
FileUtils.chmod(0o755, [File.join(TMP, "path/git"), File.join(fake, "bin/spinel")])
slow = { "SPINEL_ROOT" => fake, "PATH" => "#{TMP}/path:#{ENV.fetch("PATH")}" }
limit = -> { puts "  each build had #{File.read(File.join(TMP, "limit")).strip} seconds" }
run app, "natively", ROAD, "verify", env: slow
limit.call
run app, "natively, with more time", ROAD, "verify", "--timeout", "2000", env: slow
limit.call
run app, "natively, with a limit for each build", ROAD, "verify", env: slow.merge("ROAD_BUILD_TIMEOUT" => "70")
limit.call
run app, "a compiler that takes too long", ROAD, "verify", "--timeout", "8", env: slow.merge("SLOW" => "1")
left = begin
  Process.kill(0, File.read(File.join(TMP, "compiler")).to_i)
rescue Errno::ESRCH
  0
end
puts "  the compiler is #{left == 1 ? "still running" : "gone"}"

gemfile = File.join(app, "Gemfile")
env = Bundler.unbundled_env.merge("BUNDLE_GEMFILE" => gemfile, "GEM_PATH" => GEM_PATHS, "XDG_CACHE_HOME" => TMP, "SPINEL_ROOT" => nil)
out, status = Open3.capture2(env, RbConfig.ruby, ROAD, "verify", "--json", chdir: app, unsetenv_others: true)
json = JSON.parse(out)
outcomes = json["stages"].map { |stage| "#{stage["stage"]} #{stage["outcome"]}" }
puts "json: exit #{status.exitstatus}, #{json.slice("schema", "ok", "target")}, #{outcomes.join(", ")}"
puts "json keys: #{json["stages"].map(&:keys).uniq}"
verify app, "a wrong timeout", "--timeout", "soon"
run TMP, "outside an app", ROAD, "verify", env: { "BUNDLE_GEMFILE" => nil }
