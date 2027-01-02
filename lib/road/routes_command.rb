# CLI for `road routes`: lists the routes of an app, with their names. CRuby only. An app
# lists its own from its binary with Road::CLI#routes.
require "json"
require "optparse"
require_relative "app_loader"

class Road
  module RoutesCommand
    def self.help(program)
      <<~TEXT
        #{program} [--json] [--app CLASS] [ENTRY.rb]
          Loads ENTRY.rb (default: app.rb) and lists every route: its method, its path,
          for a route with `as: :name` its name, and the file and line of its block. Mounted
          apps' routes show under their prefix. --app picks a class when ENTRY.rb defines several apps.
      TEXT
    end

    def self.run(argv, program, out = $stdout, err = $stderr)
      options = {}
      entries = parser(options).parse(argv)
      return out.print(help(program)) || 0 if options[:help]
      return usage(program, err, "expected at most one ENTRY.rb") if entries.length > 1

      entry = entries.first || "app.rb"
      return refuse(err, program, "no such file #{entry}") unless File.file?(entry)

      list = rows(AppLoader.load_app(entry, options[:app]).router)
      out.puts options[:json] ? JSON.pretty_generate(list) : lines(list)
      0
    rescue OptionParser::ParseError => e
      usage(program, err, e.message)
    rescue StandardError, LoadError, SyntaxError => e
      refuse(err, program, e.message)
    end

    def self.parser(options)
      OptionParser.new do |parser|
        parser.on("-h", "--help") { options[:help] = true }
        parser.on("--json") { options[:json] = true }
        parser.on("--app CLASS") { |name| options[:app] = name }
      end
    end

    # Sorted by path, then method.
    def self.rows(router)
      rows = router.table.map do |route|
        file, line = place(route.action)
        { method: route.method, path: route.declared_pattern, name: route.name, file:, line: }
      end
      rows.uniq.sort_by { |row| [row[:path], row[:method], row[:name].to_s] }
    end

    # Where a route's block is, from the app's directory. Nothing for one that a gem wrote.
    def self.place(action)
      file, line = action.source_location
      return unless file && File.file?(file)

      path = File.realpath(file)
      root = "#{File.realpath(Dir.pwd)}/"
      [path.delete_prefix(root), line] if path.start_with?(root)
    end

    def self.lines(rows)
      return "no routes yet" if rows.empty?

      path = rows.map { |row| row[:path].length }.max
      name = rows.map { |row| row[:name].to_s.length }.max
      rows.map do |row|
        place = "#{row[:file]}:#{row[:line]}" if row[:file]
        "#{row[:method].ljust(7)} #{row[:path].ljust(path)}  #{row[:name].to_s.ljust(name)}  #{place}".rstrip
      end
    end

    def self.usage(program, err, message)
      err.puts "#{program}: #{message}"
      err.print help(program)
      2
    end

    def self.refuse(err, program, message)
      err.puts "#{program}: #{message}"
      1
    end
  end
end
