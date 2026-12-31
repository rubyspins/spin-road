# road generate password-reset, on CRuby (developer command, never goes into an app): what it
# refuses, a dry run, the files it changes, and the generated tests. bin/cli-check builds the
# same app natively. <tmp> is the scratch dir.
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
generate app, "help", "password-reset", "--help"
generate app, "unknown flag", "password-reset", "--bogus"
generate app, "without accounts"
generate app, "accounts", "authentication"
generate app, "dry run", "password-reset", "--dry-run"
generate app, "generate"
puts File.read(File.join(app, "Gemfile")).lines.grep(/spin-(?:jobs|mail)/)
puts File.read(File.join(app, "bin/check")).lines.grep(/--gem/)
puts File.read(File.join(app, "server.rb"))[/^cli\.command\("serve".*?^end\n/m]
puts File.read(File.join(app, "views/authentication/sign_in.erb")).lines.last
generate app, "again"
run app, "views are compiled", ROAD, "views", "--check"
run app, "tests", ROAD, "test"
puts File.read(File.join(app, "build/password_reset_test-ruby.txt"))
edit(app, "jobs.rb", "PasswordReset::Email.new)", 'PasswordReset::Email.new).register("resize", Resize.new)')
run app, "a job of the app's own", "-rbundler/setup", "-e", <<~'RUBY'
  require "./app"
  class Resize; def perform(job) = puts("resize #{job.payload}"); end
  Inventory.path = "build/password_reset_test.sqlite3"
  Jobs.queue.enqueue("resize-1", "resize", "42")
  Jobs.work
  puts Jobs.queue.counts.values_at("pending", "failed").inspect
RUBY
status = ["-rbundler/setup", "-e", 'require "./app"; puts Mailer.status']
run app, "email, not set up", *status
run app, "email, set up", *status,
  env: { "SMTP_HOST" => "smtp.example.com", "MAIL_FROM" => "a@example.com", "BASE_URL" => "https://example.com" }
run app, "email, half set up", "-rbundler/setup", "-e", 'require "./app"; begin; Mailer.status; rescue ArgumentError => e; puts e.message; end',
  env: { "SMTP_HOST" => "smtp.example.com" }

own = starter("own server")
generate own, "accounts", "authentication"
edit(own, "server.rb", "Road::Server.from_env(InventoryApp.handler).run", "Road::Server.new(InventoryApp.handler).run")
generate own, "a server.rb of its own"
edit(own, "server.rb", "Road::Server.new(InventoryApp.handler).run", "Road::Server.from_env(InventoryApp.handler).run")
File.write(File.join(own, "mailer.rb"), "# mine\n")
generate own, "a mailer.rb of its own"

jobs = starter("own jobs")
generate jobs, "accounts", "authentication"
File.write(File.join(jobs, "Gemfile"), "gem \"spin-jobs\"\n", mode: "a")
generate jobs, "jobs of its own"
