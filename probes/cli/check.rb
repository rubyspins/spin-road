# Drives a Road::CLI entry (probes/cli/app.rb) through its commands and prints each
# run's exit status, stdout and stderr. bin/probe runs it against CRuby and against the
# native binary and requires the same output; the runtime line of `version` is the
# one documented difference, so it is checked here and printed as a placeholder.
#
#   ruby probes/cli/check.rb ruby probes/cli/app.rb
#   ruby probes/cli/check.rb build/road-cli
require "open3"
require "tmpdir"

COMMAND = ARGV.dup
abort "usage: check.rb COMMAND..." if COMMAND.empty?

def run(dir, args, db: "app.sqlite3")
  env = { "CLI_PROBE_DB" => db == :unset ? nil : File.join(dir, db) }
  out, err, status = Open3.capture3(env, *COMMAND, *args)
  [status.exitstatus, out, err]
end

def show(label, result)
  code, out, err = result
  out = out.sub(/^runtime (spinel|ruby \d+\.\d+\.\d+)$/) { "runtime <#{Regexp.last_match(1).start_with?("ruby") ? "ruby" : "native"} ok>" }
  out = out.sub("runtime <ruby ok>", "runtime <ok>").sub("runtime <native ok>", "runtime <ok>")
  puts "== #{label}: exit #{code}"
  puts out unless out.empty?
  puts err.lines.map { |l| "stderr: #{l}" }.join unless err.empty?
end

Dir.mktmpdir("road-cli") do |dir|
  show "no arguments", run(dir, [])
  show "serve with arguments", run(dir, %w[serve a b])
  show "help", run(dir, ["help"])
  show "--help", run(dir, ["--help"])
  show "help with an argument", run(dir, %w[help x])
  show "version", run(dir, ["version"])
  show "unknown command", run(dir, ["deploy"])
  show "unknown subcommand", run(dir, %w[db drop])
  show "task without a name", run(dir, ["task"])
  show "task list", run(dir, %w[task list])
  show "task greet", run(dir, %w[task greet Ada])
  show "task greet without NAME", run(dir, %w[task greet])
  show "task fail", run(dir, %w[task fail])
  show "unknown task", run(dir, %w[task nope])
  show "registration errors", run(dir, ["registration"])
  show "routes", run(dir, ["routes"])
  show "routes with an argument", run(dir, %w[routes x])
  show "routes checked by requests", run(dir, %w[task routes-check])

  show "doctor, config unset", run(dir, ["doctor"], db: :unset)
  show "db status, missing file", run(dir, %w[db status])
  puts "missing file still absent: #{!File.exist?(File.join(dir, "app.sqlite3"))}"
  show "doctor, missing file", run(dir, ["doctor"])
  show "db migrate 1", run(dir, %w[db migrate 1])
  show "db status, stale", run(dir, %w[db status])
  show "doctor, stale", run(dir, ["doctor"])
  before = File.binread(File.join(dir, "app.sqlite3"))
  run(dir, %w[db status])
  puts "db status left the file unchanged: #{before == File.binread(File.join(dir, "app.sqlite3"))}"
  show "db migrate", run(dir, %w[db migrate])
  show "db status, current", run(dir, %w[db status])
  show "doctor, current", run(dir, ["doctor"])
  show "db migrate 4", run(dir, %w[db migrate 4])
  show "db status, ahead", run(dir, %w[db status])
  File.binwrite(File.join(dir, "plain.sqlite3"), "")
  show "db status, no schema_info", run(dir, %w[db status], db: "plain.sqlite3")
end
