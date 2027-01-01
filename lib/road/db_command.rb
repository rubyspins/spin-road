# `road db migrate`: runs an app's own migrate command (server.rb migrate) in the app's
# bundle, so a generated app migrates the same way on CRuby as its native binary does.
# road db seed runs db/seeds.rb the same way, in development only. CRuby only, never
# required by an app. road spin-up shares Road::DbCommand.migrate.
require "rbconfig"
require_relative "frozen_literals"
require_relative "model_command"

class Road
  module DbCommand
    SEEDS = "db/seeds.rb"
    PRODUCTION_ENV_VARS = %w[APP_ENV RACK_ENV ROAD_ENV RAILS_ENV].freeze
    MIGRATE = /\.command\(\s*["']migrate["']/

    def self.help(program)
      <<~TEXT
        #{program} migrate
          In an app made by road new (run it in the app's directory): runs the app's own
          `ruby server.rb migrate` in the app's bundle and exits with its status. The app's
          database variable (APP_DB) chooses the database, as for the binary's migrate. Refuses,
          saying what to do, without server.rb, its migrate command or a Gemfile.

        #{program} seed
          Runs the app's db/seeds.rb in the app's bundle, to fill a development database, and
          exits with its status. The app's database variable chooses the database. Refuses in
          production (APP_ENV, RACK_ENV, ROAD_ENV or RAILS_ENV). It migrates nothing, and no
          other command runs it.

        #{ModelCommand.check_help("#{program} check").rstrip}
      TEXT
    end

    def self.run(argv, program, out = $stdout, err = $stderr)
      if argv == ["-h"] || argv == ["--help"]
        out.print help(program)
        return 0
      end
      case argv.first
      when "migrate", "seed"
        unless argv.length == 1
          err.puts "road: usage: #{program} #{argv.first}"
          return 2
        end
        argv.first == "seed" ? seed(Dir.pwd, err) : migrate(Dir.pwd, err)
      when "check"
        ModelCommand.check(argv[1..], "#{program} check", out, err)
      else
        err.puts "road: usage: #{program} migrate | #{program} seed | #{program} check [--db PATH]"
        2
      end
    end

    # Runs dir's server.rb migrate; its output goes straight through. Returns its exit
    # status, or 1 after saying why an app cannot be migrated this way.
    def self.migrate(dir, err = $stderr)
      problem = layout_problem(dir)
      if problem
        err.puts "road: #{problem}"
        return 1
      end
      run_in_bundle(dir, "server.rb", "migrate")
    end

    # Runs dir's db/seeds.rb. Returns its exit status, or 1 after saying why it does not run.
    def self.seed(dir, err = $stderr)
      problem = seed_problem(dir, ENV)
      return run_in_bundle(dir, SEEDS) unless problem

      err.puts "road: #{problem}"
      1
    end

    def self.seed_problem(dir, env)
      variable = production_env_var(env)
      return "db seed is for development only (refusing under #{variable}=production)" if variable
      return "no Gemfile here: run road db seed in the app's directory" unless File.file?(File.join(dir, "Gemfile"))
      return if File.file?(File.join(dir, SEEDS))

      "no #{SEEDS} here: write one that requires ../app and adds your sample data, then run this again"
    end

    def self.production_env_var(env) = PRODUCTION_ENV_VARS.find { |name| env[name].to_s.strip.downcase == "production" }

    # Runs a Ruby file of the app; its output goes straight through. Returns its exit status.
    def self.run_in_bundle(dir, *command)
      # The app's bundle, not the one road runs in (bundle exec sets BUNDLE_LOCKFILE and
      # RUBYOPT for its own Gemfile): the environment from before any bundle, plus the app's
      # Gemfile. Everything else, the database variable included, passes through.
      env = defined?(Bundler) ? Bundler.unbundled_env : ENV.to_h
      env = FrozenLiterals.env(env.merge("BUNDLE_GEMFILE" => File.join(dir, "Gemfile")))
      # An argument array (no shell).
      pid = Process.spawn(env, RbConfig.ruby, "-rbundler/setup", *command, chdir: dir, unsetenv_others: true)
      begin
        Process.wait(pid)
      rescue Interrupt
        # Ctrl-C reaches the app's process group too; a signal sent to road alone is passed on.
        begin
          Process.kill("INT", pid)
        rescue Errno::ESRCH
          nil
        end
        Process.wait(pid)
      end
      $?.exitstatus || 128 + $?.termsig.to_i
    end

    def self.layout_problem(dir)
      server = File.join(dir, "server.rb")
      return "no server.rb here: run road db migrate in the directory of an app made by road new" unless File.file?(server)
      unless File.read(server, encoding: "UTF-8").scrub.match?(MIGRATE)
        return "server.rb has no migrate command: add one as road new's server.rb does " \
               "(cli.command(\"migrate\", ...) calling Spinoff::Migrator.run), then run this again"
      end
      return "no Gemfile beside server.rb: road db migrate runs the app in its own bundle" unless File.file?(File.join(dir, "Gemfile"))

      nil
    end
  end
end
