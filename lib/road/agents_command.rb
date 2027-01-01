# `road agents [--check]`: Road's part of an app's AGENTS.md, for the installed version. The
# starter's AGENTS.md is that part, between two markers, so `road new` and this write the same
# text. Everything outside the markers is the owner's. CRuby only, never required by an app.
require "digest"
require_relative "file_batch"
require_relative "version"

class Road
  class AgentsCommand
    FILE = "AGENTS.md"
    PART = File.read(File.join(__dir__, "../../examples/starter", FILE), encoding: "UTF-8").chomp.freeze
    # A marker alone on its line. The line may end in CRLF.
    MARKER = /^\uFEFF?[ \t]*(?<marker><!--[ \t]*road:(?<name>start|end)[ \t]*-->)[ \t]*\r?$/
    # SHA-256 of each AGENTS.md that road new wrote before it had markers.
    UNMARKED = %w[
      574476d01af17be075e0f26808d98d42b671b6f71a9e794ee56961bbb5358fba
      9c093c8d6f80e2ad5abd6aea2abf60cb084249cf03d362bc5dd9d38eb993355b
      c71d5bd18f71c17246f7454dfd847a6d2c71d85a176a7f39a71e860a020b03cd
      807fdbd2f52e53f563c236121812dae5c5c90eb1baa197f5e4199f9609c5d5f4
      0cf54834af9065231dff35b3e9e3e4e2464e0405d87a75d27e6b0e4c6b41f3d2
    ].freeze

    # state: :current, :old, :unmarked (the file has no part for Road), :missing (no file) or
    # :broken. text is what the file should hold, nil when there is nothing to write.
    Plan = Data.define(:state, :text)

    def self.help(program = "road agents")
      <<~TEXT
        #{program} [--check]
          In an app's directory: adds or updates Road's part of AGENTS.md, which tells coding
          agents what to run and which guide of the installed Road to read. That part stands
          between <!-- road:start --> and <!-- road:end -->, and the rest of the file is never
          changed. Run it after you update Road. --check changes nothing, and exits 1 when
          Road's part is missing or old.
      TEXT
    end

    def self.run(argv, program = "road agents", out: $stdout, err: $stderr)
      if argv.intersect?(%w[-h --help])
        out.print help(program)
        return 0
      end
      unless [[], ["--check"]].include?(argv)
        err.puts "road: usage: #{program} [--check]"
        return 2
      end
      problem = argv.empty? ? update(out) : check(out)
      return 0 unless problem

      err.puts "road: #{problem}"
      1
    rescue SystemCallError, IOError, FileBatch::Changed => e
      err.puts "road: could not update #{FILE} (#{e.message}). Nothing changed"
      1
    end

    # Whether the text that an older Road wrote is still there, for road doctor. An app without it is fine.
    def self.old?(dir)
      plan(read(dir)).state == :old
    rescue SystemCallError, IOError
      false
    end

    # The methods below return what is wrong, or nil.

    def self.update(out)
      return "no Gemfile here: run road agents in the app's directory" unless File.file?("Gemfile") || File.file?("gems.rb")

      before = read(Dir.pwd)
      plan = plan(before)
      return problem(plan) if plan.state == :broken

      write(before, plan.text) if plan.text
      out.puts done(plan)
    end

    def self.check(out)
      plan = plan(read(Dir.pwd))
      return problem(plan) unless plan.state == :current

      out.puts done(plan)
    end

    # The text of the app's file, or nil without one.
    def self.read(dir)
      path = File.join(dir, FILE)
      File.binread(path).force_encoding(Encoding::UTF_8) if File.exist?(path)
    end

    def self.plan(text)
      return Plan.new(:missing, "#{PART}\n") if text.nil?
      return Plan.new(:broken, nil) unless text.valid_encoding? && !text.include?("\0")

      markers = text.to_enum(:scan, MARKER).map { Regexp.last_match }
      return unmarked(text) if markers.empty?
      return Plan.new(:broken, nil) unless markers.map { |marker| marker[:name] } == %w[start end]

      marked(text, markers[0].begin(:marker), markers[1].end(:marker))
    end

    # Road's part is the characters from start up to finish.
    def self.marked(text, start, finish)
      old = text[start...finish]
      part = part_like(old)
      old == part ? Plan.new(:current, nil) : Plan.new(:old, text[0...start] + part + text[finish..])
    end

    def self.unmarked(text)
      part = "#{part_like(text)}#{line_end(text)}"
      return Plan.new(:old, part) if UNMARKED.include?(Digest::SHA256.hexdigest(text.gsub("\r\n", "\n")))
      return Plan.new(:unmarked, part) if text.empty?

      gap = text.end_with?("\n") ? line_end(text) : line_end(text) * 2
      Plan.new(:unmarked, "#{text}#{gap}#{part}")
    end

    def self.line_end(text) = text[/\r?\n/] || "\n"

    # Road's part with the line ends of text.
    def self.part_like(text) = PART.gsub("\n", line_end(text))

    def self.write(before, text)
      batch = FileBatch.new
      # A link stays one: the file it leads to changes.
      before ? batch.replace(File.realpath(FILE), before, text) : batch.create(FILE, text)
      batch.commit
    end

    def self.done(plan)
      case plan.state
      when :current then "#{FILE} is up to date with Road #{VERSION}"
      when :old then "update Road's part of #{FILE}"
      when :missing then "create #{FILE}"
      else "add Road's part at the end of #{FILE}. Your text is unchanged: remove what the new part repeats"
      end
    end

    def self.problem(plan)
      case plan.state
      when :broken
        "#{FILE} must be UTF-8 text with one <!-- road:start --> line and one <!-- road:end --> line after it, or neither. " \
        "Correct it, then run road agents. Nothing changed"
      when :old then "Road's part of #{FILE} is not the one of Road #{VERSION}: run road agents"
      when :missing then "no #{FILE} here: run road agents"
      else "#{FILE} has no part for Road: run road agents"
      end
    end

    private_class_method :update, :check, :marked, :unmarked, :line_end, :part_like, :write, :done, :problem
  end
end
