# `road verify [--ruby-only] [--json]`: every check of an app in one run, saying for each stage
# whether it passed, failed or did not run. It joins the commands Road already has, and changes
# nothing outside build/. A stage that is needed and did not run is never a success.
#
# CRuby only, never required by an app.
require "json"
require "optparse"
require "rbconfig"
require "tmpdir"
require_relative "frontend"
require_relative "migration_plan"
require_relative "paths_command"
require_relative "sql_text"
require_relative "template"
require_relative "toolchain"
require_relative "verify_stage"
require_relative "verify_tests"

class Road
  class VerifyCommand
    SCHEMA = 1
    ROAD = File.expand_path("../../bin/road", __dir__)
    TIMEOUT = 1800
    STAGES = %i[gems migrations models generated sql frontend ruby native].freeze
    WORDS = { passed: "ok", failed: "FAILED", timed_out: "TIMED OUT", not_run: "NOT RUN", skipped: "skipped" }.freeze
    # Files that Road writes from others: the file, its usual module, and the command.
    GENERATED = [%w[views.rb Views views], %w[locales.rb Locales i18n], %w[paths.rb Paths paths app.rb]].freeze
    DATABASE = /ENV\.fetch\(\s*["']([A-Z][A-Z0-9_]*)["']\s*,\s*["'][^"']+\.sqlite3?["']/
    Stage = Verify::Stage

    def self.help(program = "road verify")
      <<~TEXT
        #{program} [--ruby-only] [--json] [--timeout SECONDS]
          In an app made by road new: checks its gems, migrations, models, generated files, SQL
          text and frontend, then runs its tests on Ruby and natively. Each stage is ok, FAILED, TIMED
          OUT, NOT RUN or skipped (it does not apply), with what to do next. Installs nothing
          and changes nothing outside build/. Migrations run on a temporary database.
          --ruby-only leaves out the native tests. --json prints one JSON document. --timeout
          is for each stage, native builds included (default: #{TIMEOUT}). Exits 0 when every
          stage that is needed passed, 1 when one failed, 3 when none failed but one did not
          run, and 2 for wrong arguments.
      TEXT
    end

    def self.run(argv, program = "road verify", out: $stdout, err: $stderr, env: ENV)
      if argv.intersect?(%w[-h --help])
        out.print help(program)
        return 0
      end
      options = options(argv)
      unless options
        err.puts "road: usage: #{help(program).lines.first.strip}"
        return 2
      end
      unless File.file?("app.rb") && File.file?("Gemfile")
        err.puts "road: no app.rb and Gemfile here: run #{program} in the directory of an app made by road new"
        return 2
      end
      new(Dir.pwd, env, **options.except(:json)).run(out, json: options[:json])
    end

    # nil when they are wrong.
    def self.options(argv)
      options = { json: false, ruby_only: false, timeout: TIMEOUT }
      parser = OptionParser.new do |on|
        on.require_exact = true
        on.on("--json") { options[:json] = true }
        on.on("--ruby-only") { options[:ruby_only] = true }
        on.on("--timeout SECONDS", OptionParser::DecimalInteger) { |seconds| options[:timeout] = seconds }
      end
      options if parser.parse(argv).empty? && options[:timeout].positive?
    rescue OptionParser::ParseError
      nil
    end

    def initialize(dir, env, ruby_only:, timeout:)
      @dir = dir
      @env = env
      @ruby_only = ruby_only
      @timeout = timeout
      @stages = []
    end

    def run(out, json:)
      Dir.mktmpdir("road-verify") do |tmp|
        @scratch = File.join(tmp, "verify.sqlite3")
        # Away from the app's own database, whatever a stage runs.
        env = scratch? ? { app_text[DATABASE, 1] => @scratch } : {}
        @runner = Verify::Runner.new(@dir, env, log: File.join(tmp, "output"), timeout: @timeout)
        STAGES.each do |name|
          @stages << timed(name)
          out.puts text(@stages.last) unless json
        end
      end
      out.puts(json ? JSON.pretty_generate(document) : "verify: #{verdict}")
      status
    end

    private

    def timed(name)
      started = now
      stage = blocked(name) || send(name)
      stage.stage = name
      stage.seconds = (now - started).round(1)
      stage
    end

    # Nothing works without the gems, and the native build is slow: it waits for the rest.
    def blocked(name)
      return if name == :native && @ruby_only

      cause = name == :native ? bad.first : bad.find { |stage| stage.stage == :gems }
      Stage.waits(cause.stage) if cause
    end

    def gems = @runner.run(RbConfig.ruby, "-S", "bundle", "check", "--dry-run").stage("Gemfile", "the bundle is complete", "bundle install")

    def migrations
      index = "db/migrations.rb"
      unless file?(index)
        return Stage.skipped("the app has no #{index}") unless Dir.exist?(path("db/migrations"))

        return Stage.failed("db/migrations", "#{index} is missing", "create #{index} with one require_relative line for each migration")
      end
      _, problem = MigrationPlan.make("", read(index), dir: path("db/migrations"), index:)
      return Stage.failed(index, problem.gsub("#{@dir}/", ""), "correct #{index} as described") if problem

      scratch? ? migrate : Stage.passed("#{index} lists every migration")
    end

    def migrate
      ran = @runner.run(RbConfig.ruby, "-rbundler/setup", "server.rb", "migrate")
      ran.stage(ran.output[%r{db/migrations/\w+\.rb}] || "db/migrations", "every migration ran on an empty database",
        "correct the migration, then run road verify again")
    end

    def models
      return Stage.skipped("the app has no models") if none?("models/*.rb")
      return Stage.skipped("app.rb takes no SQLite path from a variable, so there is no temporary database to compare with") unless scratch?
      return Stage.waits(:migrations) unless @stages.last.outcome == :passed

      road("db", "check", "--db", @scratch).stage("models", "they match the migrated database", "correct the model or add a migration")
    end

    # They are stale when what they come from changed since.
    def generated
      files = GENERATED.select { |target,| generated?(target) }
      return Stage.skipped("the app has no generated files") if files.empty?

      files.each do |target, usual, name, *entry|
        arguments = [name, *module_option(target, usual), *entry]
        ran = road(*arguments, "--check")
        return ran.stage(target, "", "bundle exec road #{arguments.join(" ")}") unless ran.ok?
      end
      Stage.passed("#{files.map(&:first).join(", ")} up to date")
    end

    # For a file that was made with another module than the usual one.
    def module_option(target, usual)
      name = read(target)[/^module ([A-Z]\w*)$/, 1] if file?(target)
      name.nil? || name == usual ? [] : ["--module", name]
    end

    def generated?(target)
      case target
      when "views.rb" then !none?("views/**/*{#{Template::EXTENSIONS.join(",")}}")
      when "locales.rb" then !none?("locales/*.json")
      else file?(target) && read(target).include?(PathsCommand::GENERATED_HEADER)
      end
    end

    # It needs no database, and neither runs nor changes the text.
    def sql
      found = SqlText.scan(@dir)
      return Stage.passed("no computed value is part of SQL text") if found.empty?

      first = found.first
      others = found.drop(1).map { |finding| "#{finding.file}:#{finding.line}" }
      also = ". Also in #{others.join(", ")}" unless others.empty?
      Stage.failed("#{first.file}:#{first.line}", "#{first.call} gets SQL text with \#{#{first.value.lines.first.strip}} in it#{also}",
        "write ? and pass the value beside it, or pick the text from a constant. If it is safe: # sql: allow REASON")
    end

    def frontend
      return Stage.skipped("the app has no frontend") unless Frontend.present?(@dir)

      code = "spec, problem = Road::Frontend.load(Dir.pwd); abort(problem) if problem; exit(Road::Frontend.run_tests(spec))"
      @runner.run(RbConfig.ruby, "-rbundler/setup", "-r", File.join(__dir__, "frontend.rb"), "-e", code)
        .stage(Frontend::MANIFEST, "its checks pass", "correct the frontend, then run road verify again")
    end

    def ruby = Verify::Tests.new(@dir, @runner, "ruby").stage

    def native
      return Stage.skipped("left out by --ruby-only") if @ruby_only

      toolchain = Toolchain.resolve(env: @env)
      return Verify::Tests.new(@dir, @runner, "native").stage("SPINEL_ROOT" => toolchain.root, **build_limit) if toolchain.ok?

      Stage.not_run("Spinel: #{toolchain.detail}", "#{"unset SPINEL_ROOT, then run " if toolchain.source == :env}bundle exec road setup")
    end

    # The stage has the time limit, so a slow build gets all of it, unless the variable is set.
    def build_limit = @env["ROAD_BUILD_TIMEOUT"].to_s.empty? ? { "ROAD_BUILD_TIMEOUT" => @timeout.to_s } : {}

    def road(*) = @runner.run(RbConfig.ruby, "-rbundler/setup", ROAD, *)

    # Can the migrations run on a database of our own? app.rb must take a SQLite path from a variable.
    def scratch? = file?("server.rb") && app_text.match?(DATABASE)
    def app_text = read("app.rb")

    def path(relative) = File.join(@dir, relative)
    def file?(relative) = File.file?(path(relative))
    def none?(pattern) = Dir.glob(pattern, base: @dir).empty?
    def read(relative) = File.read(path(relative), encoding: "UTF-8").scrub
    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    def bad = @stages.reject(&:good?)

    def status
      return 0 if bad.empty?

      bad.all? { |stage| stage.outcome == :not_run } ? 3 : 1
    end

    def verdict
      return "#{bad.map(&:stage).join(", ")} did not pass" unless bad.empty?

      @ruby_only ? "all checks pass on Ruby. The native tests were left out" : "all checks pass, on Ruby and natively"
    end

    def document = { schema: SCHEMA, ok: bad.empty?, target: @ruby_only ? "ruby" : "native", stages: @stages.map(&:to_h) }

    def text(stage)
      line = format("%-10s %-9s %s", stage.stage, WORDS.fetch(stage.outcome), [stage.location, stage.evidence].compact.join(": "))
      stage.next ? "#{line}\n#{" " * 11}next: #{stage.next}" : line
    end
  end
end
