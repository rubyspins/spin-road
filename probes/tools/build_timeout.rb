# road-build's time budget, with fake compilers (CRuby only; no Spinel needed). Each fake
# writes the partial output first, as a real compiler does, and may start a grandchild
# that must not outlive a timeout. Durations print as bounds, so the output is stable.
require "tmpdir"
require "fileutils"
require "rbconfig"
require "open3"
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
      _, err, status = Open3.capture3(RbConfig.ruby, *cmd, "x.rb", "-o", "y", *args, chdir: dir)
      puts "#{name} #{args.join(" ")}: exit #{status.exitstatus}, #{err.lines.first.strip}"
    end
  end
end
