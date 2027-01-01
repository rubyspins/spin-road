# CRuby-only probe: road server, road db, road verify and road test start the app's Ruby with
# frozen string literals, as Spinel compiles them, and the app's own RUBYOPT still counts.
require "net/http"
require "stringio"
require "tmpdir"
# bin/probe sets the option for every probe. Here only the commands may.
ENV.delete("RUBYOPT")
ENV.delete("BUNDLER_ORIG_RUBYOPT")
require_relative "../../lib/road/db_command"
require_relative "../../lib/road/dev_server"
require_relative "../../lib/road/verify_stage"

ROAD_LIB = File.expand_path("../../lib", __dir__)
ROAD_BIN = File.expand_path("../../bin/road", __dir__)
SAY = 'File.write("said.txt", begin; "a" << "b"; "changed"; rescue FrozenError; "frozen"; end)'.freeze

def said = File.read("said.txt").tap { File.delete("said.txt") }

def served
  out = StringIO.new
  server = Road::DevServer.new(dir: Dir.pwd, port: 0, reload: false, out:, err: out)
  thread = Thread.new { server.run }
  sleep 0.05 until out.string.include?(server.url) || !thread.alive?
  Net::HTTP.get(URI(server.url))
ensure
  server.stop
  thread.join
end

Dir.mktmpdir do |dir|
  Dir.chdir(File.realpath(dir)) do
    File.write("say.rb", SAY)
    File.write("server.rb", <<~RUBY)
      require "#{ROAD_LIB}/road"
      require "#{ROAD_LIB}/road/server"
      class LiteralApp < Road
        get("/") { text "a".frozen? ? "frozen" : "changed" }
      end
      Road::Server.from_env(LiteralApp.handler).run
    RUBY
    puts "road server, no Gemfile: #{served}"
    File.write("Gemfile", "")
    puts "road server: #{served}"

    Road::DbCommand.run_in_bundle(Dir.pwd, "say.rb")
    puts "road db: #{said}"

    Road::Verify::Runner.new(Dir.pwd, {}, log: "log.txt", timeout: 60).run(RbConfig.ruby, "say.rb")
    puts "road verify: #{said}"

    Dir.mkdir("bin")
    File.write("bin/check", "#!/bin/sh\nexec ruby say.rb\n")
    File.chmod(0o755, "bin/check")
    system(RbConfig.ruby, ROAD_BIN, "test", "--offline", out: File::NULL, err: File::NULL)
    puts "road test: #{said}"

    ENV["RUBYOPT"] = "--disable-frozen-string-literal"
    system(RbConfig.ruby, ROAD_BIN, "test", "--offline", out: File::NULL, err: File::NULL)
    puts "road test, with your own RUBYOPT: #{said}"
  end
end
