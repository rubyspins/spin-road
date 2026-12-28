# The outbox example, end to end, against one runtime: CRuby
#   ruby examples/outbox/check.rb bundle exec ruby examples/outbox/app.rb
# or the native binary
#   road-build examples/outbox/app.rb -o build/outbox && ruby examples/outbox/check.rb build/outbox
# Every case starts from a new database and receiver, and runs each step as its own
# process, as a worker beside a server does. The two runtimes must print the same lines.
require "open3"
require "tmpdir"
require "timeout"

APP = ARGV.dup
abort "usage: ruby examples/outbox/check.rb COMMAND..." if APP.empty?
LIB = File.expand_path("../../lib", __dir__)

def run(env, *args)
  out, status = Open3.capture2e(@env.merge(env), *APP, *args)
  [out.lines.map(&:chomp).reject { |l| l.include?("RDoc") || l.include?("rdoc") }, status.exitstatus]
end

def step(label, *args, env: {})
  lines, status = run(env, *args)
  puts "#{label}: #{lines.join(" | ")}#{" (exit #{status})" unless status == 0}"
end

def receiver
  files = Dir.children(@sink).sort
  delivered = files.count { |f| f.end_with?(".txt") }
  repeats = files.select { |f| f.end_with?(".repeats") }.map { |f| "#{f.delete_suffix(".repeats")}x#{File.size(File.join(@sink, f))}" }
  "receiver: #{delivered} delivered, repeats #{repeats.empty? ? "none" : repeats.join(" ")}"
end

def scenario(name)
  Dir.mktmpdir do |dir|
    @sink = File.join(dir, "sink")
    @env = { "OUTBOX_DB" => File.join(dir, "outbox.sqlite3"), "OUTBOX_SINK" => @sink, "RUBYLIB" => LIB }
    puts "== #{name}"
    run({}, "migrate")
    Dir.mkdir(@sink)
    yield
    puts "  #{receiver}"
  end
end

scenario("a failed booking records no work") do
  step "book", "book", "ken", "--fail"
  step "status", "status"
end

scenario("two workers, twenty bookings") do
  20.times { |i| run({}, "book", "guest#{i}") }
  workers = %w[w1 w2].map do |name|
    Thread.new do
      output, status = Open3.capture2e(@env, *APP, "drain", name)
      raise "#{name} failed: #{output}" unless status.success?

      output.lines.count { |l| l.include?(" sent") }
    end
  end
  puts "deliveries by both workers: #{workers.sum(&:value)}"
  lines, = run({}, "status")
  puts "all sent once: #{lines.first.scan("=sent/1").length == 20}"
end

scenario("a transient failure is retried after a backoff") do
  run({}, "book", "mei")
  fail_once = { "OUTBOX_SINK_FAIL" => "booking-1:1" }
  step "first attempt", "once", "w1", env: fail_once
  step "at once again", "once", "w1", env: fail_once
  step "after the backoff", "once", "w1", env: fail_once.merge("OUTBOX_CLOCK_OFFSET" => "15")
  step "status", "status"
end

scenario("a worker dies holding a lease") do
  run({}, "book", "mei")
  step "w1 claims and dies", "once", "w1", env: { "OUTBOX_CRASH" => "after_claim" }
  step "w2 while the lease holds", "once", "w2"
  step "w2 after it expires", "once", "w2", env: { "OUTBOX_CLOCK_OFFSET" => "31" }
  step "status", "status"
end

scenario("a worker dies after delivering, before acknowledging") do
  run({}, "book", "mei")
  step "w1 delivers and dies", "once", "w1", env: { "OUTBOX_CRASH" => "after_deliver" }
  step "w2 after the lease expires", "once", "w2", env: { "OUTBOX_CLOCK_OFFSET" => "31" }
  step "status", "status"
end

scenario("a permanent failure stops after three attempts") do
  run({}, "book", "mei")
  always = { "OUTBOX_SINK_FAIL" => "booking-1:all" }
  step "attempt 1", "once", "w1", env: always
  step "attempt 2", "once", "w1", env: always.merge("OUTBOX_CLOCK_OFFSET" => "15")
  step "attempt 3", "once", "w1", env: always.merge("OUTBOX_CLOCK_OFFSET" => "40")
  step "later", "once", "w1", env: always.merge("OUTBOX_CLOCK_OFFSET" => "1000")
  step "status", "status"
end

# The worker loop stops on SIGTERM after its pass, and a restart picks up where it was.
def work_until(count)
  stdin, out, wait = Open3.popen2e(@env, *APP, "work", "w1")
  stdin.close
  lines = []
  Timeout.timeout(15) do
    while (line = out.gets)
      next if line.include?("RDoc") || line.include?("rdoc")

      lines << line.chomp
      break if lines.count { |l| l.include?(" sent") } == count
    end
  end
  Process.kill("TERM", wait.pid)
  status = wait.value
  lines.concat(out.read.lines.map(&:chomp).reject { |l| l.include?("RDoc") || l.include?("rdoc") })
  puts "#{lines.join(" | ")} (exit #{status.exitstatus})"
end

scenario("SIGTERM and a restart") do
  2.times { |i| run({}, "book", "guest#{i}") }
  work_until(2)
  run({}, "book", "late")
  work_until(1)
  step "status", "status"
end
