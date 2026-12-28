# frozen_string_literal: true

# Road::CLI: the command line of one compiled service. Opt-in: require "road/cli" in the
# app's entry file; a server that never requires it loads none of this.
#
#   cli = Road::CLI.new("board", revision: "2026-12-12")
#   cli.command("serve", "Serve HTTP until SIGTERM") { |args| Road::Server.from_env(Board.handler).run; 0 }
#   cli.default("serve")                     # what runs with no arguments
#   cli.task("reindex", "Rebuild the search index") { |args| Search.reindex; 0 }
#   cli.require_env("BOARD_DB")              # a doctor check
#   cli.check("database") { File.exist?(path) ? "" : "database file does not exist" }
#   exit cli.run(ARGV)
#
# Commands and tasks are registered explicitly and dispatched by name: no file scanning
# and no method lookup from user input. A command or task block takes the remaining
# arguments (an Array of Strings) and returns its exit status as an Integer. A check
# block returns "" when the prerequisite holds, or a short problem that names what is
# missing and never shows a value. Exit statuses: 0 success, 1 a failed check or
# task, 2 a usage error (unknown command or task, missing argument).
require_relative "../road"

class Road
  class CLI
    SUCCESS = 0
    FAILURE = 1
    USAGE = 2
    BUILTIN = %w[doctor help task version].freeze

    # A named command or task: action.call(args) returns the exit status.
    class Entry
      attr_reader :name, :summary, :words

      def initialize(name, summary, action)
        @name = name
        @summary = summary
        @words = name.split(" ")
        @action = action
      end

      def call(args) = @action.call(args)
    end

    # A doctor check: action.call returns "" when fine, else the problem.
    class Check
      attr_reader :name

      def initialize(name, action)
        @name = name
        @action = action
      end

      def call = @action.call
    end

    attr_reader :program

    def initialize(program, revision: "unknown")
      @program = program
      @revision = revision
      @commands = []
      @tasks = []
      @checks = []
      @default = ""
    end

    # A top-level command; the name may have several words ("db status").
    def command(name, summary, &action)
      raise ArgumentError, "#{@program}: command #{name.inspect} would shadow a built-in command" if BUILTIN.include?(name.split(" ").first.to_s)
      raise ArgumentError, "#{@program}: command #{name.inspect} is already defined" if named(@commands, name)

      @commands << Entry.new(name, summary, action)
      self
    end

    # The command that runs when the program gets no arguments.
    def default(name)
      raise ArgumentError, "#{@program}: no command #{name.inspect} to make the default" unless named(@commands, name)

      @default = name
      self
    end

    # An application task, run as `PROGRAM task NAME [ARGS]`.
    def task(name, summary, &action)
      if name.include?(" ") || name == "list" || named(@tasks, name)
        raise ArgumentError, "#{@program}: task #{name.inspect} is already defined or not allowed"
      end

      @tasks << Entry.new(name, summary, action)
      self
    end

    # A prerequisite for doctor.
    def check(name, &action)
      @checks.each do |c|
        raise ArgumentError, "#{@program}: check #{name.inspect} is already defined" if c.name == name
      end
      @checks << Check.new(name, action)
      self
    end

    # A doctor check that the environment variable is set and not blank. Only the
    # variable's name is ever printed.
    def require_env(name)
      check("env #{name}") do
        value = ENV[name]
        value.nil? || value.strip.empty? ? "#{name} is not set" : ""
      end
    end

    # Registers `routes`, read from the app's own routing table (cli.routes(App.router)):
    # mounted prefixes and typed segments appear as declared. HEAD a GET route answers
    # by fallback is marked "(via GET)"; an explicit HEAD route is not.
    def routes(router)
      command("routes", "List the HTTP routes") do |args|
        if args.empty?
          $stdout.puts CLI.route_lines(router).join("\n")
          SUCCESS
        else
          usage("routes takes no arguments")
        end
      end
    end

    # "METHOD  /pattern" lines, sorted by pattern, then method.
    def self.route_lines(router)
      explicit = {}
      router.table.each { |r| explicit["#{r.method} #{r.pattern}"] = true }
      rows = []
      router.table.each do |r|
        rows << "#{r.pattern}\t#{r.method}\t"
        rows << "#{r.pattern}\tHEAD\t (via GET)" if r.method == "GET" && !explicit["HEAD #{r.pattern}"]
      end
      rows.sort.map do |row|
        pattern, method, note = row.split("\t", 3)
        "#{method.ljust(7)} #{pattern}#{note}"
      end
    end

    # Runs argv and returns the exit status; the entry file ends with exit cli.run(ARGV).
    def run(argv)
      if argv.empty?
        return usage("no command given") if @default.empty?

        return named(@commands, @default).call([])
      end
      first = argv[0]
      rest = argv.drop(1)
      case first
      when "help", "--help", "-h"
        return usage("help takes no arguments") unless rest.empty?

        $stdout.puts help_text
        SUCCESS
      when "version", "--version"
        return usage("version takes no arguments") unless rest.empty?

        $stdout.puts version_text
        SUCCESS
      when "doctor"
        return usage("doctor takes no arguments") unless rest.empty?

        doctor
      when "task"
        run_task(rest)
      else
        entry = match(argv)
        return usage("unknown command: #{argv.join(" ")}") unless entry

        entry.call(argv.drop(entry.words.length))
      end
    end

    def help_text
      rows = @commands.map { |c| [c.name, c.name == @default ? "#{c.summary} (default)" : c.summary] }
      rows << ["doctor", "Check the registered prerequisites"]
      rows << ["help", "Show this help"]
      rows << ["task list", "List the application tasks"]
      rows << ["task NAME [ARGS]", "Run an application task"]
      rows << ["version", "Show the app revision, Road version, runtime and compiler pin"]
      "usage: #{@program} COMMAND [ARGS]\n\ncommands:\n#{table(rows.sort_by { |r| r[0] })}"
    end

    # The documented fields. runtime differs between CRuby and a native build.
    def version_text = "#{@program} #{@revision}\nroad #{Road::VERSION}\nruntime #{runtime}\nspinel-pin #{Road::SPINEL}"

    private

    def runtime
      if RUBY_ENGINE == "spinel"
        "spinel"
      else
        "ruby #{RUBY_VERSION}"
      end
    end

    def doctor
      failed = 0
      @checks.each do |check|
        problem = begin
          check.call
        rescue StandardError
          "the check raised an error"
        end
        if problem.empty?
          $stdout.puts "ok    #{check.name}"
        else
          failed += 1
          $stdout.puts "fail  #{check.name}: #{problem}"
        end
      end
      total = @checks.length
      $stdout.puts failed.zero? ? "doctor: #{total} of #{total} checks passed" : "doctor: #{failed} of #{total} checks failed"
      failed.zero? ? SUCCESS : FAILURE
    end

    def run_task(args)
      return usage("task needs a name; #{@program} task list shows them") if args.empty?

      if args[0] == "list"
        return usage("task list takes no arguments") unless args.length == 1

        if @tasks.empty?
          $stdout.puts "no tasks"
        else
          $stdout.puts table(@tasks.map { |t| [t.name, t.summary] }.sort_by { |r| r[0] })
        end
        return SUCCESS
      end
      entry = named(@tasks, args[0])
      return usage("unknown task: #{args[0]}") unless entry

      entry.call(args.drop(1))
    end

    def usage(problem)
      warn "#{@program}: #{problem}"
      warn "Run '#{@program} help' for usage."
      USAGE
    end

    # The command whose words start argv, the longest when several do.
    def match(argv)
      best = nil
      @commands.each do |c|
        n = c.words.length
        next if n > argv.length || argv.take(n) != c.words

        best = c if best.nil? || n > best.words.length
      end
      best
    end

    def named(entries, name)
      entries.each { |e| return e if e.name == name }
      nil
    end

    def table(rows)
      width = rows.map { |r| r[0].length }.max || 0
      rows.map { |r| "  #{r[0].ljust(width)}  #{r[1]}" }.join("\n")
    end
  end
end
