# road-build's time budget, with fake compilers (CRuby only; no Spinel needed). Each fake
# writes the partial output first, as a real compiler does, and may start a grandchild
# that must not outlive a timeout. Durations print as bounds, so the output is stable.
require "tmpdir"
require "fileutils"
require "rbconfig"
require "open3"
require_relative "../../lib/road/version"
require_relative "../../lib/road/build"

ROOT = File.expand_path("../..", __dir__)

# A fake compiler: writes partial bytes to tmp, records its grandchild's pid, sleeps
# seconds, then writes the full output and exits with status.
def fake(dir, tmp, seconds:, status: 0, write: true, grandchild: false)
  script = <<~RUBY
    File.write(#{tmp.inspect}, "partial")
    if #{grandchild}
      child = Process.spawn("sleep", "60")
      File.write(#{File.join(dir, "grandchild.pid").inspect}, child.to_s)
    end
    File.write(#{File.join(dir, "started").inspect}, "")
    sleep #{seconds}
    File.write(#{tmp.inspect}, "binary") if #{write}
    exit #{status}
  RUBY
  [RbConfig.ruby, "-e", script]
end

def alive?(pid)
  20.times do
    Process.kill(0, pid)
    sleep 0.05
  end
  true
rescue Errno::ESRCH
  false
end

def state(out, tmp) = "output #{File.exist?(out) ? File.read(out).inspect : "missing"}, partial file #{File.exist?(tmp) ? "left" : "removed"}"

Dir.mktmpdir do |dir|
  out = File.join(dir, "app")
  tmp = "#{out}.new"
  puts "default budget: #{Road::Build::DEFAULT_TIMEOUT} s"

  r = Road::Build.compile(fake(dir, tmp, seconds: 0), tmp, out, 5)
  puts "normal: #{r.outcome}, #{state(out, tmp)}"

  File.write(out, "previous")
  r = Road::Build.compile(fake(dir, tmp, seconds: 1.5), tmp, out, 3)
  puts "slow, within the budget: #{r.outcome}, at least 1.5 s: #{r.seconds >= 1.5}, #{state(out, tmp)}"

  File.write(out, "previous")
  r = Road::Build.compile(fake(dir, tmp, seconds: 30, grandchild: true), tmp, out, 1)
  grandchild = File.read(File.join(dir, "grandchild.pid")).to_i
  puts "1-second budget: #{r.outcome} after under 2.5 s: #{r.seconds < 2.5}, #{state(out, tmp)}, " \
       "grandchild #{alive?(grandchild) ? "still running" : "gone"}"

  r = Road::Build.compile(fake(dir, tmp, seconds: 0, status: 3, grandchild: true), tmp, out, 5)
  raise "child of failed compiler survived" if alive?(File.read(File.join(dir, "grandchild.pid")).to_i)

  puts "compiler fails: #{r.outcome} (exit #{r.exit_status}), #{state(out, tmp)}"

  r = Road::Build.compile(fake(dir, tmp, seconds: 0, write: false).tap { |c| c[2] = c[2].sub(/File.write\(.*"partial"\)\n/, "") }, tmp, out, 5)
  puts "exits 0 without output: #{r.outcome} (exit #{r.exit_status}), #{state(out, tmp)}"

  # road-build itself stopped while compiling: SIGTERM and Ctrl-C.
  %w[TERM INT].each do |signal|
    File.delete(File.join(dir, "started")) if File.exist?(File.join(dir, "started"))
    runner = <<~RUBY
      require #{File.join(ROOT, "lib/road/build").inspect}
      Road::Build.compile(#{fake(dir, tmp, seconds: 30, grandchild: true).inspect}, #{tmp.inspect}, #{out.inspect}, 60)
    RUBY
    pid = Process.spawn(RbConfig.ruby, "-e", runner, err: File::NULL)
    sleep 0.05 until File.exist?(File.join(dir, "started"))
    Process.kill(signal, pid)
    _, status = Process.wait2(pid)
    grandchild = File.read(File.join(dir, "grandchild.pid")).to_i
    puts "road-build gets SIG#{signal}: stopped by #{Signal.signame(status.termsig.to_i)}, #{state(out, tmp)}, " \
         "grandchild #{alive?(grandchild) ? "still running" : "gone"}"
  end

  %w[180 1 9999999].each { |v| puts "--timeout #{v}: #{Road::Build.timeout_value(v)}" }
  ["0", "-5", "abc", "1.5", "", "10000000"].each do |v|
    Road::Build.timeout_value(v)
    puts "--timeout #{v.inspect}: accepted"
  rescue ArgumentError => e
    puts "--timeout #{v.inspect}: #{e.message}"
  end

  # Both spellings refuse a bad budget before looking for the compiler.
  [["road-build", [File.join(ROOT, "bin/road-build")]], ["road build", [File.join(ROOT, "bin/road"), "build"]]].each do |name, cmd|
    [["--timeout", "0"], ["--timeout"]].each do |args|
      _, err, status = Open3.capture3({ "ROAD_BUILD_TIMEOUT" => nil }, RbConfig.ruby, *cmd, "x.rb", "-o", "y", *args, chdir: dir)
      puts "#{name} #{args.join(" ")}: exit #{status.exitstatus}, #{err.lines.first.strip}"
    end
  end

  puts "default_timeout unset: #{Road::Build.default_timeout({})}"
  puts "default_timeout empty: #{Road::Build.default_timeout({ "ROAD_BUILD_TIMEOUT" => "" })}"
  %w[1 300].each { |v| puts "default_timeout #{v}: #{Road::Build.default_timeout({ "ROAD_BUILD_TIMEOUT" => v })}" }
  ["0", "-1", "abc", "1.5", "10000000"].each do |v|
    Road::Build.default_timeout({ "ROAD_BUILD_TIMEOUT" => v })
    puts "default_timeout #{v.inspect}: accepted"
  rescue ArgumentError => e
    puts "default_timeout #{v.inspect}: #{e.message}"
  end

  [["road-build", [File.join(ROOT, "bin/road-build")]], ["road build", [File.join(ROOT, "bin/road"), "build"]]].each do |name, cmd|
    %w[0 -1 abc].each do |v|
      _, err, status = Open3.capture3({ "ROAD_BUILD_TIMEOUT" => v }, RbConfig.ruby, *cmd, "x.rb", "-o", "y", chdir: dir)
      puts "#{name} ROAD_BUILD_TIMEOUT=#{v}: exit #{status.exitstatus}, #{err.lines.first.strip}"
    end
  end

  help_out, _, help_status = Open3.capture3({ "ROAD_BUILD_TIMEOUT" => "bad" }, RbConfig.ruby, File.join(ROOT, "bin/road-build"), "--help")
  puts "road-build --help: exit #{help_status.exitstatus}, mentions ROAD_BUILD_TIMEOUT: #{help_out.include?("ROAD_BUILD_TIMEOUT")}"

  # End-to-end ROAD_BUILD_TIMEOUT and --timeout precedence with a fake compiler.
  fake_bin = File.join(dir, "fake_bin")
  fake_spinel = File.join(dir, "fake_spinel")
  app = File.join(dir, "sample_app")
  FileUtils.mkdir_p([fake_bin, File.join(fake_spinel, "bin"), app])
  File.write(File.join(fake_bin, "git"), "#!/bin/sh\necho #{Road::SPINEL}\n")
  File.chmod(0o755, File.join(fake_bin, "git"))
  File.write(File.join(fake_spinel, "bin/spinel"), <<~SH)
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo "spinel #{Road::SPINEL[0, 12]}"; exit 0; fi
    if [ -n "$FAKE_SLEEP" ]; then sleep "$FAKE_SLEEP"; fi
    while [ $# -gt 1 ]; do if [ "$1" = "-o" ]; then printf '#!/bin/sh\\n' > "$2"; chmod +x "$2"; fi; shift; done
  SH
  File.chmod(0o755, File.join(fake_spinel, "bin/spinel"))
  File.write(File.join(app, "server.rb"), "puts 'ok'\n")
  cli_env = {
    "PATH" => "#{fake_bin}:#{File.dirname(RbConfig.ruby)}:/bin:/usr/bin",
    "SPINEL_ROOT" => fake_spinel,
    "HOME" => dir,
    "LANG" => "en_US.UTF-8"
  }

  _, err, status = Open3.capture3(cli_env.merge("ROAD_BUILD_TIMEOUT" => "1", "FAKE_SLEEP" => "5"),
    RbConfig.ruby, File.join(ROOT, "bin/road-build"), "server.rb", "-o", "build/app", chdir: app, unsetenv_others: true)
  puts "ROAD_BUILD_TIMEOUT=1 slow compile: exit #{status.exitstatus}, mentions 1-second budget: #{err.include?("1-second budget")}"

  _, _, status = Open3.capture3(cli_env.merge("ROAD_BUILD_TIMEOUT" => "1", "FAKE_SLEEP" => "1.2"),
    RbConfig.ruby, File.join(ROOT, "bin/road-build"), "server.rb", "-o", "build/app", "--timeout", "4", chdir: app, unsetenv_others: true)
  puts "--timeout 4 overrides ROAD_BUILD_TIMEOUT=1: exit #{status.exitstatus}, built: #{File.file?(File.join(app, "build/app"))}"

  File.delete(File.join(app, "build/app"))
  _, _, status = Open3.capture3(cli_env.merge("ROAD_BUILD_TIMEOUT" => "abc", "FAKE_SLEEP" => "0"),
    RbConfig.ruby, File.join(ROOT, "bin/road-build"), "server.rb", "-o", "build/app", "--timeout", "4", chdir: app, unsetenv_others: true)
  puts "--timeout 4 overrides invalid ROAD_BUILD_TIMEOUT: exit #{status.exitstatus}, built: #{File.file?(File.join(app, "build/app"))}"
end
