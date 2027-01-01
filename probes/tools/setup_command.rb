# road setup and Road::Toolchain, on CRuby (offline, no GitHub access):
# isolated HOME with spaces, conflicting global spinel on PATH, untouched shell files,
# dry run, missing tools, mismatched explicit SPINEL_ROOT, cold install, offline cache hit,
# two simultaneous installs serialized on flock, wrong revision (aborts before make),
# failed fetch, stalled download, interrupted build (no orphan child, no staging leftover), survival of the
# last working cache, and CRuby-only road test before setup vs mismatched SPINEL_ROOT.
require "open3"
require "tmpdir"
require "fileutils"
require "rbconfig"
require "stringio"
require "socket"
require_relative "../../lib/road/setup_command"

ROOT = File.expand_path("../..", __dir__)
ROAD = File.join(ROOT, "bin/road")
SPINOFF = Gem.loaded_specs.fetch("spin-off").full_gem_path
PLAT_ARCH = "#{Road::Toolchain.platform}-#{Road::Toolchain.arch}"

def clean(text, reps)
  out = text.dup
  reps.each { |from, to| out = out.gsub(from, to) }
  out.gsub(/-j\d+/, "-j<jobs>")
end

def make_mock_repo(dir, count_file:, slow: false, bad_version: false, bad_smoke: false, sleep_pid_file: nil)
  FileUtils.mkdir_p(dir)
  run_git = ->(*args) { system("git", "-C", dir, *args, out: File::NULL, err: File::NULL, exception: true) }
  run_git.call("init")
  run_git.call("config", "user.email", "test@example.com")
  run_git.call("config", "user.name", "Test")

  slow_line = slow ? "sleep 60 & echo $! > #{sleep_pid_file.inspect}; wait\n" : ""
  ver_line = bad_version ? 'ver="00000000"' : 'ver="$(git rev-parse --short=10 HEAD)"'
  smoke_out = bad_smoke ? "wrong-output" : "road-setup-smoke"

  File.write(File.join(dir, "build.sh"), <<~SH)
    #!/bin/sh
    set -eu
    echo built >> #{count_file.inspect}
    #{slow_line}#{ver_line}
    mkdir -p bin
    cat > bin/spinel <<EOF
    #!/bin/sh
    if [ "\\$1" = "--version" ]; then
      echo "spinel mock ($ver)"
      exit 0
    fi
    out=""
    while [ "\\$#" -gt 0 ]; do
      if [ "\\$1" = "-o" ]; then out="\\$2"; shift 2; else shift; fi
    done
    printf '#!/bin/sh\\necho #{smoke_out}\\n' > "\\$out"
    chmod +x "\\$out"
    EOF
    chmod +x bin/spinel
  SH
  File.chmod(0o755, File.join(dir, "build.sh"))
  File.write(File.join(dir, "Makefile"), ".PHONY: all deps\nall:\n\t@sh ./build.sh\ndeps:\n\t@echo deps-ok > .deps-done\n")
  run_git.call("add", "Makefile", "build.sh")
  run_git.call("commit", "-m", "mock spinel")
  IO.popen(["git", "-C", dir, "rev-parse", "HEAD"], &:read).strip
end

def run_cli(env, label, *args, chdir: ROOT, reps: [])
  out, err, status = Open3.capture3(env, RbConfig.ruby, ROAD, *args, chdir:, unsetenv_others: true)
  puts "#{label}: exit #{status.exitstatus}"
  clean(out + err, reps).each_line { |line| puts "  #{line.rstrip}" }
end

Dir.mktmpdir do |base|
  tmp = File.realpath(base)
  home = File.join(tmp, "my home")
  bad_bin = File.join(tmp, "bad bin")
  FileUtils.mkdir_p(home)
  FileUtils.mkdir_p(bad_bin)
  File.write(File.join(home, ".zshrc"), "# keep untouched\n")
  File.write(File.join(home, ".bashrc"), "# keep untouched\n")
  # Conflicting global spinel on PATH that must never be used or chosen.
  File.write(File.join(bad_bin, "spinel"), "#!/bin/sh\necho wrong-global-compiler\nexit 99\n")
  File.chmod(0o755, File.join(bad_bin, "spinel"))

  base_env = (defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h).merge(
    "HOME" => home,
    "XDG_CACHE_HOME" => "",
    "SPINEL_ROOT" => "",
    "ROAD_OFFLINE" => nil,
    "PATH" => "#{bad_bin}#{File::PATH_SEPARATOR}#{ENV.fetch("PATH", "")}"
  )

  reps = [
    [tmp, "<tmp>"],
    [PLAT_ARCH, "<plat>-<arch>"],
    [Road::SPINEL, "<spinel-pin>"],
    [Road::SPINEL[0, 12], "<spinel-pin12>"],
    [Road::VERSION, "<road-version>"]
  ]

  run_cli(base_env, "help setup", "help", "setup", reps:)
  run_cli(base_env, "reject url flag", "setup", "--url", "https://evil.example/spinel.git", reps:)
  run_cli(base_env, "reject extra arg", "setup", "extra", reps:)
  run_cli(base_env.merge("PATH" => ""), "missing tools dry run", "setup", "--dry-run", reps:)
  run_cli(base_env, "offline dry run", "setup", "--dry-run", reps:)
  puts "home untouched after dry run: #{Dir.children(home).sort.inspect}"

  # Explicit SPINEL_ROOT with wrong revision must fail visibly without modifying it.
  wrong_root = File.join(tmp, "wrong checkout")
  wrong_sha = make_mock_repo(wrong_root, count_file: File.join(tmp, "wrong.count"))
  reps << [wrong_sha, "<wrong-sha>"] << [wrong_sha[0, 12], "<wrong-sha12>"]
  wrong_env = base_env.merge("SPINEL_ROOT" => wrong_root)
  run_cli(wrong_env, "mismatched SPINEL_ROOT setup", "setup", reps:)
  run_cli(wrong_env, "mismatched SPINEL_ROOT dry run", "setup", "--dry-run", reps:)
  puts "wrong checkout untouched: #{IO.popen(["git", "-C", wrong_root, "rev-parse", "HEAD"], &:read).strip == wrong_sha}"

  # Starter app: road test --offline runs CRuby only before setup; mismatched SPINEL_ROOT fails.
  app = File.join(tmp, "my app")
  FileUtils.mkdir_p(app)
  File.readlines(File.join(ROOT, "examples/starter/FILES"), chomp: true).each do |rel|
    next if rel.empty? || rel.start_with?("#")

    src = File.join(ROOT, "examples/starter", rel)
    dst = File.join(app, rel)
    FileUtils.mkdir_p(File.dirname(dst))
    FileUtils.cp(src, dst)
    File.chmod(File.stat(src).mode & 0o777, dst)
  end
  File.write(File.join(app, "Gemfile"), <<~RUBY)
    gem "spin-road", path: #{ROOT.inspect}
    gem "spin-off", path: #{SPINOFF.inspect}
    gem "sqlite3"
  RUBY
  # The app's bundle resolves against the gems this probe runs with (CI installs them
  # under vendor/bundle, which the environment from before any bundle does not name).
  gem_paths = (Gem.path + [Gem.default_dir]).uniq.join(File::PATH_SEPARATOR)
  app_env = base_env.merge("BUNDLE_GEMFILE" => File.join(app, "Gemfile"), "GEM_PATH" => gem_paths,
    "INVENTORY_DB" => nil)
  run_cli(app_env, "road test --offline before setup (CRuby only)", "test", "--offline", chdir: app, reps:)
  run_cli(app_env.merge("SPINEL_ROOT" => wrong_root), "road test with mismatched SPINEL_ROOT", "test", chdir: app, reps:)

  # Cold install into isolated HOME with spaces via Road::SetupCommand.ensure.
  count_file = File.join(tmp, "build.count")
  good_repo = File.join(tmp, "mock spinel")
  good_sha = make_mock_repo(good_repo, count_file:)
  reps << [good_sha, "<good-sha>"] << [good_sha[0, 12], "<good-sha12>"]

  out = StringIO.new
  err = StringIO.new
  status, res = Road::SetupCommand.ensure(out:, err:, env: base_env, revision: good_sha, repo: "file://#{good_repo}")
  puts "cold setup: exit #{status}, source #{res.source}, ok #{res.ok?}, builds #{File.exist?(count_file) ? File.readlines(count_file).length : 0}"
  clean(out.string + err.string, reps).each_line { |line| puts "  #{line.rstrip}" }

  # Offline cache hit: delete remote repo and confirm setup still succeeds offline.
  FileUtils.rm_rf(good_repo)
  out2 = StringIO.new
  err2 = StringIO.new
  status2, res2 = Road::SetupCommand.ensure(out: out2, err: err2, env: base_env, revision: good_sha, repo: "file://#{good_repo}")
  puts "offline cache hit: exit #{status2}, source #{res2.source}, ok #{res2.ok?}, builds #{File.readlines(count_file).length}"
  clean(out2.string + err2.string, reps).each_line { |line| puts "  #{line.rstrip}" }

  # First native use (road build, road test): a cache miss installs the pin, unless offline
  # or SPINEL_ROOT is set; the next use is a cache hit.
  auto_count = File.join(tmp, "auto.count")
  auto_repo = File.join(tmp, "auto spinel")
  auto_sha = make_mock_repo(auto_repo, count_file: auto_count)
  reps << [auto_sha, "<auto-sha>"] << [auto_sha[0, 12], "<auto-sha12>"]
  auto_builds = -> { File.exist?(auto_count) ? File.readlines(auto_count).length : 0 }
  [
    ["native use offline", base_env, { offline: true }],
    ["native use with ROAD_OFFLINE=1", base_env.merge("ROAD_OFFLINE" => "1"), {}],
    ["native use with mismatched SPINEL_ROOT", wrong_env, {}],
    ["first native use", base_env, {}],
    ["second native use", base_env, {}]
  ].each do |label, env, opts|
    err_auto = StringIO.new
    res = Road::SetupCommand.ensure_for_native(err: err_auto, env:, revision: auto_sha,
      repo: "file://#{auto_repo}", **opts)
    puts "#{label}: source #{res.source}, ok #{res.ok?}, builds #{auto_builds.call}"
    clean(err_auto.string, reps).each_line { |line| puts "  #{line.rstrip}" }
  end

  # Spinel leaves OpenSSL out when its headers are missing, and its Makefile remembers that.
  headers = File.join(tmp, "headers")
  ssl_repo = File.join(tmp, "ssl spinel")
  make_mock_repo(ssl_repo, count_file: File.join(tmp, "ssl.count"))
  FileUtils.mkdir_p(File.join(ssl_repo, "packages/openssl"))
  File.write(File.join(ssl_repo, "packages/openssl/sp_openssl.c"), "")
  File.write(File.join(ssl_repo, "ssl.sh"), <<~SH)
    mkdir -p build
    [ -f build/.probe.mk ] || { [ -f "#{headers}" ] && echo yes || echo no; } > build/.probe.mk
    if [ "$(cat build/.probe.mk)" = yes ]; then touch packages/openssl/sp_openssl.o; fi
  SH
  File.write(File.join(ssl_repo, "Makefile"), ".PHONY: all deps\nall:\n\t@sh ./build.sh\n\t@sh ./ssl.sh\ndeps:\n\t@true\n")
  system("git", "-C", ssl_repo, "add", ".", exception: true)
  system("git", "-C", ssl_repo, "commit", "-qm", "with openssl", exception: true)
  ssl_sha = IO.popen(["git", "-C", ssl_repo, "rev-parse", "HEAD"], &:read).strip
  reps << [ssl_sha, "<ssl-sha>"] << [ssl_sha[0, 12], "<ssl-sha12>"]
  ["setup without OpenSSL headers", "again, still without", "after installing them", "and once more"].each_with_index do |label, turn|
    File.write(headers, "") if turn == 2
    out_ssl = StringIO.new
    status, ssl = Road::SetupCommand.ensure(out: out_ssl, err: out_ssl, env: base_env, revision: ssl_sha, repo: "file://#{ssl_repo}")
    puts "#{label}: exit #{status}, openssl #{Road::Toolchain.openssl?(ssl.root)}"
    clean(out_ssl.string, reps).each_line { |line| puts "  #{line.rstrip}" }
  end

  # Last working cache survives: failed fetch, wrong revision, bad binary version, bad smoke compile.
  err_fetch = StringIO.new
  s_fetch, = Road::SetupCommand.ensure(out: StringIO.new, err: err_fetch, env: base_env,
    revision: "a" * 40, repo: "file://#{File.join(tmp, "missing-repo")}")
  puts "failed fetch: exit #{s_fetch}"
  puts "  #{err_fetch.string.lines.first.to_s.strip}"

  # A server that accepts and never answers: Git's low-speed limits end the download.
  limits = Road::SetupCommand.child_env(base_env)
  puts "download limits: #{limits.values_at("GIT_HTTP_LOW_SPEED_LIMIT", "GIT_HTTP_LOW_SPEED_TIME").inspect}"
  silent = TCPServer.new("127.0.0.1", 0)
  err_stall = StringIO.new
  s_stall, = Road::SetupCommand.ensure(out: StringIO.new, err: err_stall, revision: "c" * 40,
    env: base_env.merge("GIT_HTTP_LOW_SPEED_TIME" => "1", "no_proxy" => "127.0.0.1"),
    repo: "http://127.0.0.1:#{silent.addr[1]}/spinel.git")
  silent.close
  puts "stalled download: exit #{s_stall}, too slow: #{err_stall.string.include?("too slow")}"
  puts "  #{err_stall.string.lines.first.to_s.strip}"

  unmatched_count = File.join(tmp, "unmatched.count")
  unmatched_repo = File.join(tmp, "unmatched repo")
  make_mock_repo(unmatched_repo, count_file: unmatched_count)
  err_rev = StringIO.new
  s_rev, = Road::SetupCommand.ensure(out: StringIO.new, err: err_rev, env: base_env,
    revision: "b" * 40, repo: "file://#{unmatched_repo}")
  puts "wrong revision in repo: exit #{s_rev}, make ran: #{File.exist?(unmatched_count)}"
  puts "  #{err_rev.string.lines.first.to_s.strip}"

  badver_repo = File.join(tmp, "badver repo")
  badver_sha = make_mock_repo(badver_repo, count_file: File.join(tmp, "badver.count"), bad_version: true)
  reps << [badver_sha, "<badver-sha>"] << [badver_sha[0, 12], "<badver-sha12>"]
  err_bv = StringIO.new
  s_bv, = Road::SetupCommand.ensure(out: StringIO.new, err: err_bv, env: base_env,
    revision: badver_sha, repo: "file://#{badver_repo}")
  puts "bad binary version: exit #{s_bv}, published: #{File.exist?(Road::Toolchain.cache_dir(badver_sha, env: base_env))}"
  puts "  #{clean(err_bv.string.lines.first.to_s.strip, reps)}"

  badsmoke_repo = File.join(tmp, "badsmoke repo")
  badsmoke_sha = make_mock_repo(badsmoke_repo, count_file: File.join(tmp, "badsmoke.count"), bad_smoke: true)
  err_bs = StringIO.new
  s_bs, = Road::SetupCommand.ensure(out: StringIO.new, err: err_bs, env: base_env,
    revision: badsmoke_sha, repo: "file://#{badsmoke_repo}")
  puts "failed smoke compile: exit #{s_bs}, published: #{File.exist?(Road::Toolchain.cache_dir(badsmoke_sha, env: base_env))}"
  puts "  #{err_bs.string.lines.first.to_s.strip}"

  # Interrupted build: SIGTERM during make kills grandchild and leaves no staging dir.
  sleep_pid_file = File.join(tmp, "slow.pid")
  slow_repo = File.join(tmp, "slow repo")
  slow_sha = make_mock_repo(slow_repo, count_file: File.join(tmp, "slow.count"), slow: true, sleep_pid_file:)
  script = <<~RUBY
    require #{File.join(ROOT, "lib/road/setup_command").inspect}
    status, = Road::SetupCommand.ensure(out: $stdout, err: $stderr, revision: #{slow_sha.inspect}, repo: #{"file://#{slow_repo}".inspect})
    exit status
  RUBY
  int_pid = Process.spawn(base_env, RbConfig.ruby, "-e", script, out: File::NULL, err: File::NULL, unsetenv_others: true)
  100.times do
    break if File.exist?(sleep_pid_file) && !File.read(sleep_pid_file).strip.empty?

    sleep 0.05
  end
  grandchild = File.exist?(sleep_pid_file) ? File.read(sleep_pid_file).strip.to_i : 0
  Process.kill("TERM", int_pid)
  _, int_status = Process.wait2(int_pid)
  sleep 0.1
  grandchild_alive = begin
    grandchild > 0 && Process.kill(0, grandchild) && true
  rescue Errno::ESRCH
    false
  end
  staging_left = Dir.children(Road::Toolchain.cache_root(env: base_env)).select { |e| e.start_with?(".staging-") }
  puts "interrupted build: exit_ok #{!int_status.success?}, grandchild_alive #{grandchild_alive}, staging_left #{staging_left.length}, published #{File.exist?(Road::Toolchain.cache_dir(
    slow_sha, env: base_env
))}"

  # Verify the earlier working cache survived every failure and interrupt above.
  survived = Road::Toolchain.resolve(env: base_env, revision: good_sha)
  puts "last working cache survived: #{survived.ok? && survived.source == :cache}"

  # Two simultaneous cold installs serialize on flock and build exactly once.
  race_count = File.join(tmp, "race.count")
  race_repo = File.join(tmp, "race repo")
  race_sha = make_mock_repo(race_repo, count_file: race_count)
  race_script = <<~RUBY
    require #{File.join(ROOT, "lib/road/setup_command").inspect}
    status, = Road::SetupCommand.ensure(out: $stdout, err: $stderr, revision: #{race_sha.inspect}, repo: #{"file://#{race_repo}".inspect})
    exit status
  RUBY
  p1 = Process.spawn(base_env, RbConfig.ruby, "-e", race_script, out: File::NULL, err: File::NULL, unsetenv_others: true)
  p2 = Process.spawn(base_env, RbConfig.ruby, "-e", race_script, out: File::NULL, err: File::NULL, unsetenv_others: true)
  _, s1 = Process.wait2(p1)
  _, s2 = Process.wait2(p2)
  race_res = Road::Toolchain.resolve(env: base_env, revision: race_sha)
  puts "simultaneous setup: statuses [#{s1.exitstatus}, #{s2.exitstatus}], builds #{File.readlines(race_count).length}, ok #{race_res.ok?}"

  # Shell files untouched and conflicting global compiler never touched.
  puts "shell files untouched: #{File.read(File.join(home,
    ".zshrc")) == "# keep untouched\n" && File.read(File.join(home, ".bashrc")) == "# keep untouched\n"}"
end
