# CRuby-only probe for `road spin-up` (Road::SpinUpCommand), offline:
# help outside an app, CLI validation, production refusal, unsupported layouts,
# ambiguous database targets, offline --dry-run (CRuby and --check-native) with
# unchanged filesystem and no app/Gemfile eval, database-free app, starter app in
# a path with spaces (cold bundle install -> migrate -> HTTP write -> SIGINT clean
# shutdown -> warm offline repeat with surviving record and no repeated migration),
# different bundled Road version handoff without recursion, --check-native refusal
# on mismatched SPINEL_ROOT without running later steps, and stop-on-failure for
# failed bundle install, failed checks, failed migration, and occupied port.
require "fileutils"
require "net/http"
require "open3"
require "rbconfig"
require "socket"
require "timeout"
require "tmpdir"
require_relative "../../lib/road/spin_up_command"

ROOT = File.expand_path("../..", __dir__)
ROAD = File.join(ROOT, "bin/road")
SPINOFF = Gem.loaded_specs.fetch("spin-off").full_gem_path
GEM_PATHS = (Gem.path + [Gem.default_dir]).uniq.join(File::PATH_SEPARATOR)
PLAT_ARCH = "#{Road::Toolchain.platform}-#{Road::Toolchain.arch}"

def clean(text, reps)
  out = text.dup
  reps.each { |from, to| out = out.gsub(from, to) }
  out.gsub(/-j\d+/, "-j<jobs>")
end

def tree_snapshot(dir)
  Dir.glob("**/*", File::FNM_DOTMATCH, base: dir)
    .reject { |p| p == "." || p == ".." || p.end_with?("/.", "/..") }
    .sort
    .map do |rel|
      full = File.join(dir, rel)
      File.directory?(full) ? "d:#{rel}" : "f:#{rel}:#{File.size(full)}"
    end
end

def copy_starter(dest, include_spinoff: true)
  FileUtils.mkdir_p(dest)
  File.readlines(File.join(ROOT, "examples/starter/FILES"), chomp: true).each do |rel|
    next if rel.empty? || rel.start_with?("#")

    src = File.join(ROOT, "examples/starter", rel)
    dst = File.join(dest, rel)
    FileUtils.mkdir_p(File.dirname(dst))
    FileUtils.cp(src, dst)
    File.chmod(File.stat(src).mode & 0o777, dst)
  end
  gemfile = %(gem "spin-road", path: #{ROOT.inspect}\n)
  gemfile << %(gem "spin-off", path: #{SPINOFF.inspect}\n) if include_spinoff
  gemfile << %(gem "sqlite3"\n) if include_spinoff
  File.write(File.join(dest, "Gemfile"), gemfile)
end

def run_cli(env, label, *args, chdir:, reps:)
  out, err, status = Open3.capture3(env, RbConfig.ruby, ROAD, *args, chdir:, unsetenv_others: true)
  puts "#{label}: exit #{status.exitstatus}"
  clean(out + err, reps).each_line { |line| puts "  #{line.rstrip}" }
  [status.exitstatus, out, err]
end

def free_port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }

def port_closed?(port)
  TCPSocket.new("127.0.0.1", port).close
  false
rescue Errno::ECONNREFUSED
  true
end

def read_until(io, pattern, timeout: 15)
  buf = +""
  Timeout.timeout(timeout) do
    buf << io.readpartial(4096) until buf.include?(pattern)
  end
  buf
end

def http_req(port, method, path, body = nil)
  http = Net::HTTP.new("127.0.0.1", port)
  req = Net::HTTP.const_get(method.capitalize).new(path)
  if body
    req["Content-Type"] = "application/json"
    req.body = body
  end
  res = http.request(req)
  "#{res.code} #{res.body}"
end

def start_spin_up(env, dir, port, *extra)
  out_r, out_w = IO.pipe
  err_r, err_w = IO.pipe
  pid = Process.spawn(env, RbConfig.ruby, ROAD, "spin-up", "--port", port.to_s, "--poll", "0.05", *extra,
    chdir: dir, out: out_w, err: err_w, pgroup: true, unsetenv_others: true)
  out_w.close
  err_w.close
  [pid, out_r, err_r]
end

def stop_spin_up(pid, sig, out_r, err_r)
  Process.kill(sig, pid)
  _, status = Timeout.timeout(8) { Process.wait2(pid) }
  rest_out = out_r.read.to_s
  rest_err = err_r.read.to_s
  [status.exitstatus, rest_out, rest_err]
ensure
  out_r.close unless out_r.closed?
  err_r.close unless err_r.closed?
end

Dir.mktmpdir do |base|
  tmp = File.realpath(base)
  home = File.join(tmp, "my home")
  bad_bin = File.join(tmp, "bad bin")
  empty_dir = File.join(tmp, "empty dir")
  FileUtils.mkdir_p(home)
  FileUtils.mkdir_p(bad_bin)
  FileUtils.mkdir_p(empty_dir)
  File.write(File.join(home, ".zshrc"), "# keep untouched\n")
  # Conflicting global spinel on PATH that must never block CRuby or be used.
  File.write(File.join(bad_bin, "spinel"), "#!/bin/sh\necho wrong-global-compiler\nexit 99\n")
  File.chmod(0o755, File.join(bad_bin, "spinel"))

  base_env = (defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h).merge(
    "HOME" => home,
    "XDG_CACHE_HOME" => "",
    "SPINEL_ROOT" => "",
    "GEM_PATH" => GEM_PATHS,
    "PATH" => "#{bad_bin}#{File::PATH_SEPARATOR}#{ENV.fetch("PATH", "")}"
  )
  %w[APP_ENV RACK_ENV ROAD_ENV RAILS_ENV DATABASE_URL INVENTORY_DB].each { |k| base_env.delete(k) }

  reps = [
    [tmp, "<tmp>"],
    [PLAT_ARCH, "<plat>-<arch>"],
    [Road::SPINEL, "<spinel-pin>"],
    [Road::SPINEL[0, 12], "<spinel-pin12>"],
    [Road::VERSION, "<road-version>"]
  ]

  # 1. Help and CLI validation outside an app.
  run_cli(base_env, "help spin-up", "help", "spin-up", chdir: empty_dir, reps:)
  run_cli(base_env, "spin-up --help", "spin-up", "--help", chdir: empty_dir, reps:)
  run_cli(base_env, "unknown flag", "spin-up", "--bogus", chdir: empty_dir, reps:)
  run_cli(base_env, "bad port", "spin-up", "--port", "abc", chdir: empty_dir, reps:)

  # 2. Unsupported layouts and ambiguous database targets before side effects.
  run_cli(base_env, "missing Gemfile", "spin-up", chdir: empty_dir, reps:)

  gemfile_only = File.join(tmp, "gemfile only")
  FileUtils.mkdir_p(gemfile_only)
  File.write(File.join(gemfile_only, "Gemfile"), "gem \"spin-road\", path: #{ROOT.inspect}\n")
  run_cli(base_env, "missing entry", "spin-up", chdir: gemfile_only, reps:)

  ambig_layout = File.join(tmp, "ambig layout")
  FileUtils.mkdir_p(File.join(ambig_layout, "db"))
  File.write(File.join(ambig_layout, "Gemfile"), "gem \"spin-road\", path: #{ROOT.inspect}\n")
  File.write(File.join(ambig_layout, "server.rb"), "puts :ok\n")
  File.write(File.join(ambig_layout, "db/migrations.rb"), "# empty\n")
  run_cli(base_env, "ambiguous migrations without migrate cmd", "spin-up", chdir: ambig_layout, reps:)

  # 3. Production refusal & offline --dry-run on starter app (verify unchanged filesystem & no eval).
  dry_app = File.join(tmp, "dry app")
  copy_starter(dry_app)
  File.write(File.join(dry_app, "Gemfile"), "raise 'must not eval Gemfile'\n" + File.read(File.join(dry_app, "Gemfile")))
  File.write(File.join(dry_app, "app.rb"), "raise 'must not eval app.rb'\n" + File.read(File.join(dry_app, "app.rb")))
  before_dry = tree_snapshot(dry_app)
  before_home = tree_snapshot(home)

  %w[APP_ENV RACK_ENV ROAD_ENV RAILS_ENV].each do |var|
    run_cli(base_env.merge(var => "production"), "production #{var}", "spin-up", chdir: dry_app, reps:)
  end

  run_cli(base_env.merge("INVENTORY_DB" => File.join(tmp, "a.sqlite3"), "DATABASE_URL" => "sqlite3:///tmp/b.sqlite3"),
    "ambiguous db both env vars", "spin-up", chdir: dry_app, reps:)
  run_cli(base_env.merge("DATABASE_URL" => "postgres://user:pass@localhost/inventory"),
    "ambiguous db non-sqlite url", "spin-up", chdir: dry_app, reps:)
  run_cli(base_env.merge("INVENTORY_DB" => empty_dir),
    "ambiguous db points to dir", "spin-up", chdir: dry_app, reps:)

  run_cli(base_env, "dry-run CRuby", "spin-up", "--dry-run", chdir: dry_app, reps:)
  run_cli(base_env, "dry-run --check-native", "spin-up", "--dry-run", "--check-native", chdir: dry_app, reps:)
  puts "dry-run filesystem unchanged: #{tree_snapshot(dry_app) == before_dry && tree_snapshot(home) == before_home}"

  # 4. Database-free app: skips migration cleanly, starts server, answers HTTP, exits 0 on SIGINT.
  dbfree = File.join(tmp, "db free app")
  FileUtils.mkdir_p(dbfree)
  File.write(File.join(dbfree, "Gemfile"), "gem \"spin-road\", path: #{ROOT.inspect}\n")
  File.write(File.join(dbfree, "app.rb"), <<~RUBY)
    require "road"
    class FreeApp < Road
      get("/ping") { text "pong" }
      get("/markers") { text ENV.key?("ROAD_SPIN_UP_REEXEC").to_s + "," + ENV.key?("ROAD_SPIN_UP_DIR").to_s }
    end
  RUBY
  File.write(File.join(dbfree, "server.rb"), <<~RUBY)
    require_relative "app"
    require "road/server"
    Road::Server.from_env(FreeApp.handler).run
  RUBY
  port_free = free_port
  pid, out_r, err_r = start_spin_up(base_env, dbfree, port_free)
  begin
    banner = read_until(out_r, "listening on http://127.0.0.1:#{port_free}")
    res = http_req(port_free, "GET", "/ping")
    markers = http_req(port_free, "GET", "/markers")
    code, _, err_s = stop_spin_up(pid, "INT", out_r, err_r)
    pid = nil
    puts "db-free app: migrate_skipped=#{banner.include?("migrate skipped")} http=#{res} app_sees_reexec_markers=#{markers} exit=#{code} port_closed=#{port_closed?(port_free)} err_empty=#{err_s.strip.empty?}"
  ensure
    if pid
      begin
        Process.kill("KILL", -pid)
      rescue StandardError
        nil
      end
      begin
        Process.wait(pid)
      rescue StandardError
        nil
      end
    end
  end

  # 5. Full starter app in a path with spaces: cold start -> write record -> SIGINT -> warm offline repeat.
  app = File.join(tmp, "my app")
  copy_starter(app)
  db_path = File.join(tmp, "my app db.sqlite3")
  app_env = base_env.merge("INVENTORY_DB" => db_path)

  port1 = free_port
  pid, out_r, err_r = start_spin_up(app_env, app, port1)
  begin
    banner1 = read_until(out_r, "listening on http://127.0.0.1:#{port1}")
    post_res = http_req(port1, "POST", "/items", '{"name":"Dune","quantity":2}')
    get_res = http_req(port1, "GET", "/items/1")
    code1, _, err1 = stop_spin_up(pid, "INT", out_r, err_r)
    pid = nil
    puts "starter cold: installed=#{banner1.include?("installing gems")} migrated=#{banner1.include?("at schema version 1")} post=#{post_res} get=#{get_res} exit=#{code1} port_closed=#{port_closed?(port1)} err_empty=#{err1.strip.empty?}"
  ensure
    if pid
      begin
        Process.kill("KILL", -pid)
      rescue StandardError
        nil
      end
      begin
        Process.wait(pid)
      rescue StandardError
        nil
      end
    end
  end

  # Warm repeat: Gemfile.lock present, bundle up to date, record survives, no repeated migration.
  port2 = free_port
  pid, out_r, err_r = start_spin_up(app_env, app, port2)
  begin
    banner2 = read_until(out_r, "listening on http://127.0.0.1:#{port2}")
    get_res2 = http_req(port2, "GET", "/items/1")
    code2, _, err2 = stop_spin_up(pid, "TERM", out_r, err_r)
    pid = nil
    puts "starter warm: up_to_date=#{banner2.include?("bundle up to date")} no_install=#{!banner2.include?("installing gems")} schema_v1=#{banner2.include?("at schema version 1")} survived=#{get_res2} exit=#{code2} port_closed=#{port_closed?(port2)} err_empty=#{err2.strip.empty?}"
  ensure
    if pid
      begin
        Process.kill("KILL", -pid)
      rescue StandardError
        nil
      end
      begin
        Process.wait(pid)
      rescue StandardError
        nil
      end
    end
  end

  # 6. Different bundled Road version handoff without recursive startup.
  alt_road = File.join(tmp, "alt road")
  FileUtils.mkdir_p(File.join(alt_road, "bin"))
  FileUtils.mkdir_p(File.join(alt_road, "lib/road"))
  File.write(File.join(alt_road, "spin-road.gemspec"), <<~RUBY)
    Gem::Specification.new do |s|
      s.name = "spin-road"
      s.version = "9.9.9.test"
      s.summary = "stub"
      s.authors = ["Test"]
      s.files = ["bin/road", "lib/road/version.rb"]
      s.bindir = "bin"
      s.executables = ["road"]
    end
  RUBY
  File.write(File.join(alt_road, "lib/road/version.rb"), <<~RUBY)
    class Road
      VERSION = "9.9.9.test"
      SPINEL = "1111111111111111111111111111111111111111"
    end
  RUBY
  File.write(File.join(alt_road, "bin/road"), <<~RUBY)
    #!/usr/bin/env ruby
    require_relative "../lib/road/version"
    puts "bundled-road: version=\#{Road::VERSION} spinel=\#{Road::SPINEL[0, 12]} reexec=\#{ENV["ROAD_SPIN_UP_REEXEC"]} args=\#{ARGV.join(" ")}"
    exit 0
  RUBY
  File.chmod(0o755, File.join(alt_road, "bin/road"))

  alt_app = File.join(tmp, "alt app")
  FileUtils.mkdir_p(alt_app)
  File.write(File.join(alt_app, "Gemfile"), "gem \"spin-road\", path: #{alt_road.inspect}\n")
  File.write(File.join(alt_app, "server.rb"), "puts :stub\n")
  run_cli(base_env, "different bundled road handoff", "spin-up", "--port", "4599", chdir: alt_app, reps:)

  # 7. --check-native with mismatched explicit SPINEL_ROOT: fails at setup, checkout untouched, no DB created.
  wrong_spinel = File.join(tmp, "wrong spinel")
  FileUtils.mkdir_p(wrong_spinel)
  system("git", "-C", wrong_spinel, "init", out: File::NULL, err: File::NULL, exception: true)
  system("git", "-C", wrong_spinel, "config", "user.email", "test@example.com", out: File::NULL, err: File::NULL, exception: true)
  system("git", "-C", wrong_spinel, "config", "user.name", "Test", out: File::NULL, err: File::NULL, exception: true)
  File.write(File.join(wrong_spinel, "README"), "x\n")
  system("git", "-C", wrong_spinel, "add", "README", out: File::NULL, err: File::NULL, exception: true)
  system("git", "-C", wrong_spinel, "commit", "-m", "wrong", out: File::NULL, err: File::NULL, exception: true)
  wrong_sha = IO.popen(["git", "-C", wrong_spinel, "rev-parse", "HEAD"], &:read).strip
  reps << [wrong_sha, "<wrong-sha>"] << [wrong_sha[0, 12], "<wrong-sha12>"]

  native_db = File.join(tmp, "should-not-exist-native.sqlite3")
  run_cli(app_env.merge("SPINEL_ROOT" => wrong_spinel, "INVENTORY_DB" => native_db),
    "check-native mismatched SPINEL_ROOT", "spin-up", "--check-native", chdir: app, reps:)
  puts "after setup failure: checkout_untouched=#{IO.popen(["git", "-C", wrong_spinel, "rev-parse", "HEAD"],
    &:read).strip == wrong_sha} db_absent=#{!File.exist?(native_db)}"

  # 8. Stop-on-failure: failed bundle install, failed checks, failed migration, occupied port.
  bad_bundle_app = File.join(tmp, "bad bundle app")
  copy_starter(bad_bundle_app)
  File.write(File.join(bad_bundle_app, "Gemfile"), "source \"file://#{File.join(tmp, "no-such-registry")}\"\ngem \"no_such_road_gem_xyz_999\"\n")
  bad_bundle_db = File.join(tmp, "bad-bundle.sqlite3")
  _, err_bb, st_bb = Open3.capture3(base_env.merge("INVENTORY_DB" => bad_bundle_db),
    RbConfig.ruby, ROAD, "spin-up", chdir: bad_bundle_app, unsetenv_others: true)
  puts "failed bundle install: exit_nonzero=#{st_bb.exitstatus != 0} step_named=#{err_bb.include?("step 'bundle install'")} retry_shown=#{err_bb.include?("retry with: bundle install")} db_absent=#{!File.exist?(bad_bundle_db)}"

  no_spinoff_app = File.join(tmp, "no spinoff app")
  copy_starter(no_spinoff_app, include_spinoff: false)
  no_spinoff_db = File.join(tmp, "no-spinoff.sqlite3")
  run_cli(base_env.merge("INVENTORY_DB" => no_spinoff_db),
    "failed checks (missing spin-off)", "spin-up", chdir: no_spinoff_app, reps:)
  puts "after failed checks: db_absent=#{!File.exist?(no_spinoff_db)}"

  broken_mig_app = File.join(tmp, "broken mig app")
  copy_starter(broken_mig_app)
  File.write(File.join(broken_mig_app, "db/migrations/002_broken.rb"), "Spinoff.migration(2) { |_s| raise 'migration boom' }\n")
  File.write(File.join(broken_mig_app, "db/migrations.rb"),
    File.read(File.join(broken_mig_app, "db/migrations.rb")) + "require_relative \"migrations/002_broken\"\n")
  broken_mig_db = File.join(tmp, "broken-mig.sqlite3")
  broken_port = free_port
  _, err_bm, st_bm = Open3.capture3(base_env.merge("INVENTORY_DB" => broken_mig_db),
    RbConfig.ruby, ROAD, "spin-up", "--port", broken_port.to_s,
    chdir: broken_mig_app, unsetenv_others: true)
  puts "failed migration: exit=#{st_bm.exitstatus} error_shown=#{err_bm.include?("migration boom")} step_named=#{err_bm.include?("step 'road db migrate'")} retry_shown=#{err_bm.include?("bundle exec road db migrate")} port_closed=#{port_closed?(broken_port)}"

  # Occupied port: pre-bind a TCPServer and ensure spin-up refuses cleanly.
  occupied = TCPServer.new("127.0.0.1", 0)
  occ_port = occupied.addr[1]
  reps << [occ_port.to_s, "<occ-port>"]
  begin
    run_cli(app_env, "occupied port", "spin-up", "--port", occ_port.to_s, chdir: app, reps:)
  ensure
    occupied.close
  end

  puts "shell file untouched: #{File.read(File.join(home, ".zshrc")) == "# keep untouched\n"}"
end
