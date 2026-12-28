# CRuby only: Rack middleware in config.ru, which the native binary never runs
# (lib/road/rack_middleware.rb). road-build and road build refuse before compiling, road
# doctor warns, and --allow-rack-middleware builds anyway. SPINEL_ROOT points at a fake
# compiler that records any call, so a refusal is seen never to reach it; the real
# compile after --allow-rack-middleware is in bin/cli-check.
# Run: ruby probes/rack/middleware_warning.rb
require "open3"
require "tmpdir"
require_relative "../../lib/road/rack_middleware"

ROOT = File.expand_path("../..", __dir__)

Dir.mktmpdir do |tmp|
  tmp = File.realpath(tmp)
  fake = File.join(tmp, "fake-spinel")
  called = File.join(tmp, "COMPILER-CALLED")
  Dir.mkdir(fake)
  Dir.mkdir(File.join(fake, "bin"))
  File.write(File.join(fake, "bin/spinel"), "#!/bin/sh\ntouch #{called}\nexit 1\n")
  File.chmod(0o755, File.join(fake, "bin/spinel"))

  app = lambda do |name, ru, entry: "server.rb", gemfile: false|
    dir = File.join(tmp, name)
    Dir.mkdir(dir)
    File.write(File.join(dir, "Gemfile"), "source \"https://rubygems.org\"\n") if gemfile
    File.write(File.join(dir, "config.ru"), ru) if ru
    path = File.join(dir, entry)
    Dir.mkdir(File.dirname(path)) unless Dir.exist?(File.dirname(path))
    File.write(path, "puts \"compiled\"\n")
    [dir, path]
  end
  report = lambda do |label, cmd, dir, path, *extra|
    File.delete(called) if File.exist?(called)
    argv = cmd == :road ? [RbConfig.ruby, File.join(ROOT, "bin/road"), "build"] : [RbConfig.ruby, File.join(ROOT, "bin/road-build")]
    out, status = Open3.capture2e({ "SPINEL_ROOT" => fake }, *argv, path, "-o", File.join(dir, "out/app"), *extra, chdir: dir)
    puts "#{label} (#{cmd}): exit #{status.exitstatus}, compiler reached: #{File.exist?(called)}"
    out.lines.each { |l| puts "  #{l.chomp.gsub(tmp, "$TMP")}" }
  end

  explicit, = app.call("explicit", <<~RU)
    builder.use Rack::Lint
    public_send("use", Rack::Deflater)
    use provider("private-value")::Middleware
  RU
  findings = Road::RackMiddleware.scan(explicit)
  raise "missed middleware" unless findings.map(&:name) == ["Rack::Lint", "Rack::Deflater", nil]
  raise "disclosed argument" if Road::RackMiddleware.warning(explicit).include?("private-value")

  cases = {
    "plain" => "use Rack::Attack\nrun App\n",
    "parentheses" => "use(Rack::Attack)\nrun App\n",
    "several lines" => "use(\n  Rack::Session::Cookie,\n  secret: ENV.fetch(\"SESSION_SECRET\")\n)\nrun App\n",
    "conditional" => "if ENV[\"RACK_ENV\"] == \"development\"\n  use Rack::Lint\nend\nrun App\n",
    "argument not echoed" => "use Rack::Auth::Basic, \"realm\" do |u, p| p == \"hunter2\" end\nrun App\n",
    "computed class" => "klass = Object.const_get(ENV.fetch(\"MW\"))\nuse klass\nrun App\n",
    "send" => "send(:use, Rack::Deflater)\nrun App\n",
    "eval" => "eval(File.read(\"middleware.rb\"))\nrun App\n",
    "invalid syntax" => "use Rack::Attack,\nrun App\n",
    "comments and strings" => "# use Commented::Out\nputs \"use In::A::String\"\nrun App\n",
    "inert" => "File.write(\"SENTINEL\", \"ran\")\nuse Rack::Attack\nrun App\n"
  }
  cases.each_with_index do |(label, ru), i|
    dir, path = app.call("case#{i}", ru)
    report.call(label, :"road-build", dir, path)
    puts "  config.ru ran: #{File.exist?(File.join(dir, "SENTINEL"))}" if label == "inert"
  end

  dir, path = app.call("none", nil)
  report.call("no config.ru", :"road-build", dir, path)
  dir, path = app.call("clean", "require_relative \"app\"\nrun App\n")
  report.call("run App only", :"road-build", dir, path)

  # config.ru at the project root, the entry below it: both tools look there.
  dir, path = app.call("nested", "use Rack::Attack\nrun App\n", entry: "bin/server.rb", gemfile: true)
  report.call("entry in bin/, config.ru at the root", :road, dir, path)
  report.call("the same, acknowledged", :road, dir, path, "--allow-rack-middleware")
  out, = Open3.capture2e(RbConfig.ruby, File.join(ROOT, "bin/road"), "doctor", chdir: dir)
  puts "doctor: #{out.lines.grep(/config\.ru/).first.to_s.chomp.gsub(tmp, "$TMP")}"
  out, = Open3.capture2e(RbConfig.ruby, File.join(ROOT, "bin/road"), "doctor", chdir: File.join(tmp, "clean"))
  puts "doctor, clean: #{out.lines.grep(/config\.ru/).first.to_s.chomp}"

  # A parent project's config.ru is not this app's.
  outer = File.join(tmp, "outer")
  Dir.mkdir(outer)
  File.write(File.join(outer, "config.ru"), "use Parent::Middleware\nrun Parent\n")
  inner = File.join(outer, "inner")
  Dir.mkdir(inner)
  File.write(File.join(inner, "Gemfile"), "source \"https://rubygems.org\"\n")
  puts "parent project ignored: #{Road::RackMiddleware.scan(inner).empty?}"
end
