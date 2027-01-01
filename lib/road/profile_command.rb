# `road profile`: road server with spin-profiler attached, then a report when it stops. Each
# start of the app writes its own capture in build/profile/, readable by you alone. The app's
# files don't change, and a native build never loads any of this. CRuby only.
require "fileutils"
require_relative "dev_server"

class Road
  class ProfileCommand < DevServer
    CAPTURES = File.join("build", "profile")
    KEEP = 20
    PRELOAD = File.expand_path("profile_app.rb", __dir__)
    MISSING = <<~TEXT.chomp
      spin-profiler is not in the app's bundle. Add this to the Gemfile, then run bundle install:
        gem "spin-profiler", "~> 0.5", group: :development
    TEXT

    def self.help(program = "road profile")
      <<~TEXT
        #{program} [ENTRY] [--port PORT] [--bind HOST] [--no-reload] [--poll SECONDS]
          Runs the app as road server does, and records how long each request takes and which
          kinds of query it makes. Use the app in a browser, then press Ctrl-C: it prints the
          routes with their times and query counts, and where a query repeats in a loop. Needs
          the spin-profiler gem in the app's Gemfile. Captures stay in #{CAPTURES}/, without SQL
          text, parameters or other values.
      TEXT
    end

    def self.run_cli(argv, program = "road profile", out = $stdout, err = $stderr, dir: Dir.pwd)
      return usage(program, err, "--check-native belongs to road server") if argv.include?("--check-native")

      super
    end

    def run
      return refuse("needs a Ruby entry such as server.rb, not #{@entry}") if @entry.end_with?(".ru")
      return refuse("no Gemfile here: run this in the directory of an app") unless File.file?(File.join(@dir, "Gemfile"))
      return refuse(MISSING) unless profiler?

      FileUtils.mkdir_p(File.join(@dir, CAPTURES), mode: 0o700)
      status = super
      report if status == 0
      status
    end

    private

    def refuse(message)
      @err.puts "#{@program}: #{message}"
      1
    end

    def bundled(*args, **)
      env = DevServer.project_bundle_env(@dir)
      system(env, RbConfig.ruby, "-rbundler/setup", *args, chdir: @dir, unsetenv_others: true, **)
    end

    def profiler? = bundled("-e", 'require "spin_profiler"', out: File::NULL, err: File::NULL)

    def spawn_child
      @starts = (@starts || 0) + 1
      @session ||= Time.now.strftime("%Y%m%d-%H%M%S-#{Process.pid}")
      @capture = File.join(CAPTURES, "#{@session}-#{@starts}.jsonl")
      before = ENV["ROAD_PROFILE"]
      ENV["ROAD_PROFILE"] = @capture
      super
    ensure
      ENV["ROAD_PROFILE"] = before
    end

    def child_command = super.insert(-2, "-r#{PRELOAD}")

    # The last start that answered a request: an edit just before Ctrl-C leaves an empty one.
    def report
      captures = Dir[File.join(@dir, CAPTURES, "#{@session}-*.jsonl")].sort_by { |path| path[/(\d+)\.jsonl\z/, 1].to_i }
      last = captures.reverse.find { |path| File.foreach(path).any? { |line| line.include?('"kind":"request.start"') } }
      prune
      return @out.puts("#{@program}: no request was made, so there is nothing to report") unless last

      path = last.delete_prefix("#{@dir}/")
      @out.puts "#{@program}: #{path}#{", the last of #{captures.size} starts" if captures.size > 1}"
      @out.flush
      cli = 'load Gem.bin_path("spin-profiler", "spin-profiler")'
      bundled("-e", cli, "summary", path, out: @out, err: @err)
      bundled("-e", cli, "check", path, out: @out, err: @err)
    end

    def prune
      old = Dir[File.join(@dir, CAPTURES, "*.jsonl*")].sort_by { |path| File.mtime(path) }[0...-KEEP]
      old&.each { |path| File.delete(path) }
    end
  end
end
