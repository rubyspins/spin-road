# road generate resource --access, on CRuby (developer command, never goes into an app): what it
# refuses, the routes and models it writes, and the generated tests. bin/cli-check builds the
# same resources natively. <tmp> is the scratch dir.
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
  out.gsub(TMP, "<tmp>").each_line { |line| puts "  #{line.rstrip}" }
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

def resource(app, label, name, *) = generate(app, label, "resource", name, "title:string", "pages:integer:optional", *)

app = starter("my app")
resource app, "an unknown kind", "note", "--access", "everyone"
resource app, "no kind", "note", "--access"
resource app, "without accounts", "note", "--access", "owner"
generate app, "accounts", "authentication"
generate app, "a field called account_id", "resource", "note", "account_id:integer", "--access=owner"
resource app, "dry run", "note", "--access", "owner", "--dry-run"
resource app, "owner, JSON", "note", "--access", "owner"
resource app, "owner, HTML", "letter", "--access=owner", "--html"
resource app, "signed-in, JSON", "plan", "--access", "signed-in"
resource app, "signed-in, HTML", "memo", "--access", "signed-in", "--html"
resource app, "public, chosen", "poster", "--access", "public"
resource app, "public, not chosen", "leaflet"
puts File.read(File.join(app, "db/migrations/003_create_notes.rb"))
puts File.read(File.join(app, "models/note.rb")).lines.first(12)
puts File.read(File.join(app, "routes/notes.rb"))
puts File.read(File.join(app, "routes/letters.rb")).lines.first(16)
puts File.read(File.join(app, "routes/plans.rb")).lines.first(12)
run app, "views are compiled", ROAD, "views", "--check"
run app, "tests", ROAD, "test"
%w[notes letters plans memos].each { |name| puts name, File.read(File.join(app, "build/#{name}_test-ruby.txt")) }
