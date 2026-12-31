# road generate two-factor, on CRuby (developer command, never goes into an app): what it refuses,
# a dry run, the files it changes, and the generated tests, with password resets beside it.
# bin/cli-check builds the same app natively. <tmp> is the scratch dir.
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

app = starter("my app")
generate app, "without accounts", "two-factor"
generate app, "accounts", "authentication"
generate app, "password reset", "password-reset"
edit(app, "routes/session.rb", "Authentication.sign_in(found)", "Authentication.sign_in(found) # mine")
generate app, "a sign-in of another shape", "two-factor"
edit(app, "routes/session.rb", "Authentication.sign_in(found) # mine", "Authentication.sign_in(found)")
generate app, "dry run", "two-factor", "--dry-run"
generate app, "generate", "two-factor"
puts File.read(File.join(app, "routes/session.rb"))[/^    if found\.nil\?$.*?^    end\n/m]
puts File.read(File.join(app, "server.rb"))[/^cli\.command\("turn-off-two-factor".*?^end\n/m]
puts File.read(File.join(app, "bin/check")).lines.grep(/--gem/)
generate app, "again", "two-factor"
run app, "views are compiled", ROAD, "views", "--check"
run app, "tests", ROAD, "test"
puts File.read(File.join(app, "build/two_factor_test-ruby.txt"))
