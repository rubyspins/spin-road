# road emails, on CRuby (developer command, never goes into an app): what it refuses, the emails
# it shows, the page it writes, and that nothing is sent or changed. <tmp> is the scratch dir.
require "socket"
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
  out.gsub(TMP, "<tmp>").gsub(%r{(password-reset|email-confirmation)/[\w-]{20,}}, "\\1/<token>").each_line { |line| puts "  #{line.rstrip}" }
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

def emails(app, label, *, **) = run(app, label, ROAD, "emails", *, **)

app = starter("my app")
emails app, "an app without email"
generate app, "accounts", "authentication"
generate app, "email", "password-reset"
generate app, "confirmed addresses", "email-confirmation"
emails app, "in production", env: { "RACK_ENV" => "production" }
emails app, "an unknown option", "--send"

# A mail server and a database that must not be touched.
server = TCPServer.new("127.0.0.1", 0)
mine = File.join(app, "mine.sqlite3")
File.write(mine, "my records")
settings = { "SMTP_HOST" => "127.0.0.1", "SMTP_PORT" => server.addr[1].to_s, "SMTP_SECURITY" => "none", "MAIL_FROM" => "Shop <hello@example.com>",
             "BASE_URL" => "https://shop.example", "INVENTORY_DB" => mine }
emails app, "the page", env: settings
page = File.join(app, "build/emails.html")
puts "  mail server: #{server.accept_nonblock(exception: false) == :wait_readable ? "not called" : "CALLED"}, " \
     "my database: #{File.read(mine) == "my records" ? "kept" : "CHANGED"}, tmp/mail: #{Dir.exist?(File.join(app, "tmp/mail")) ? "WRITTEN" : "none"}"
puts "  links in the page: #{File.read(page).scan(%r{https://shop\.example/[\w-]+/}).tally}"

File.write(File.join(app, "test/email_previews.rb"), <<~RUBY)
  EmailPreviews.add("welcome") do |account|
    SpinMail::FileDelivery.new("tmp/mail").deliver(SpinMail::Message.new(from: "a@example.com", to: account.email, subject: "Hi <Ada> ✓",
      html: "<p>Welcome</p><script>alert(1)</script>"))
  end
  EmailPreviews.add("quiet") { |_account| nil }
RUBY
emails app, "own emails", env: settings
puts File.read(page)[%r{<h2>welcome.*?</html>}m]
emails app, "printed", "--print"
File.write(File.join(app, "test/email_previews.rb"), "raise \"no luck\"\n")
emails app, "a preview that breaks"
run TMP, "outside an app", ROAD, "emails"
