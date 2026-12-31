# The views compiler's command line, shared by `road views` and `road-views` so the two
# spellings parse the same arguments and write the same bytes. CRuby only, like
# road/template, and never required by an app.
#
#   road views [--check] [--module NAME] [VIEWS_DIR] [OUT.rb]
#
# VIEWS_DIR defaults to views (an app's directory), OUT.rb to VIEWS_DIR.rb beside it, NAME
# to Views. --check compares OUT.rb with what the templates make now, writes nothing, and
# exits 1 when it is stale or missing, naming the templates that changed and the command
# that regenerates it.
require "shellwords"
require_relative "template"

class Road
  module ViewsCommand
    MODULE_NAME = /\A[A-Z][A-Za-z0-9_]*\z/
    HEADER = /^  # (.+(?:#{Regexp.union(Template::EXTENSIONS)}))$/

    def self.help(program)
      <<~TEXT
        #{program} [--check] [--module NAME] [VIEWS_DIR] [OUT.rb]
          Compiles VIEWS_DIR/**/*.erb (default: views) into OUT.rb (default: VIEWS_DIR.rb, so
          views.rb), one method of module NAME (default: Views) per template. .haml and .slim
          files work beside them with the spin-weave gem. --check writes
          nothing: it exits 1 when OUT.rb is missing or differs from what the templates make
          now, and names the changed templates and the command to run. road views and
          road-views take the same arguments and write the same file.
      TEXT
    end

    # Runs the command; returns the exit status (0 done or current, 1 failed or stale,
    # 2 bad arguments).
    def self.run(argv, program, out = $stdout, err = $stderr)
      check = false
      module_name = "Views"
      positional = []
      args = argv.dup
      until args.empty?
        arg = args.shift
        case arg
        when "-h", "--help"
          out.print help(program)
          return 0
        when "--check" then check = true
        when "--module"
          module_name = args.shift
          return usage(program, err, "--module needs a module name") if module_name.nil?
        when /\A--module=(.*)\z/ then module_name = Regexp.last_match(1)
        when /\A-/ then return usage(program, err, "unknown option #{arg}")
        else positional << arg
        end
      end
      return usage(program, err, "more than VIEWS_DIR and OUT.rb given") if positional.length > 2
      return usage(program, err, "--module takes a constant name such as Views (got #{module_name.inspect})") unless MODULE_NAME.match?(module_name)

      dir = positional[0] || "views"
      dir = dir.chomp("/") unless dir == "/"
      target = positional[1] || "#{dir}.rb"
      unless File.directory?(dir)
        return refuse(err, program, "no views directory #{dir}#{" here (pass VIEWS_DIR)" unless positional[0]}")
      end

      begin
        source = Road::Template.compile_dir(dir, module_name)
      rescue ArgumentError, SystemCallError => e
        return refuse(err, program, e.message)
      end
      again = rerun(program, module_name, positional, dir)
      return check_file(target, source, again, out, err, program) if check

      write_file(Template.pattern("#{dir}/**", sections(source).keys), target, source, out, err, program)
    end

    def self.check_file(target, source, again, out, err, program)
      return refuse(err, program, "#{target} does not exist: run #{again}") unless File.file?(target)

      current = File.binread(target).force_encoding("UTF-8")
      return refuse(err, program, "#{target} is stale (invalid UTF-8): run #{again}") unless current.valid_encoding?

      if current == source
        out.puts "#{target} is current"
        return 0
      end
      refuse(err, program, "#{target} is stale#{changes(current, source)}: run #{again}")
    rescue SystemCallError => e
      refuse(err, program, "cannot check #{target}: #{e.message}")
    end

    # Writes the whole file or nothing: a new file beside it, then a rename.
    def self.write_file(templates, target, source, out, err, program)
      parent = File.dirname(target)
      return refuse(err, program, "no directory #{parent} for #{target}") unless File.directory?(parent)

      staged = File.join(parent, ".#{File.basename(target)}.#{Process.pid}.tmp")
      created = false
      begin
        File.open(staged, "wbx") do |file|
          created = true
          file.write(source)
        end
        File.rename(staged, target)
      rescue SystemCallError => e
        return refuse(err, program, "cannot write #{target}: #{e.message}")
      ensure
        File.delete(staged) if created && File.exist?(staged)
      end
      out.puts "#{templates} -> #{target}"
      0
    end

    # " (changed: a.erb; new: b.erb; removed: c.erb)" from the generated files' per-template
    # sections, or "" when they cannot be told apart (a different module name, a hand edit).
    def self.changes(current, source)
      was = sections(current)
      now = sections(source)
      notes = []
      changed = now.keys.select { |name| was.key?(name) && was[name] != now[name] }
      notes << "changed: #{changed.join(", ")}" unless changed.empty?
      added = now.keys - was.keys
      notes << "new: #{added.join(", ")}" unless added.empty?
      removed = was.keys - now.keys
      notes << "removed: #{removed.join(", ")}" unless removed.empty?
      notes.empty? ? "" : " (#{notes.join("; ")})"
    end

    # Template path => its method's source, from a generated file.
    def self.sections(text)
      found = {}
      name = nil
      text.each_line do |line|
        if (m = HEADER.match(line.chomp))
          name = m[1]
          found[name] = +""
        elsif name
          found[name] << line
        end
      end
      found
    end

    # The command that regenerates the file, quoted for a shell.
    def self.rerun(program, module_name, positional, dir)
      words = []
      words += ["--module", module_name] unless module_name == "Views"
      words << (positional[0] ? dir : nil)
      words << positional[1]
      [program, *words.compact.map { |w| Shellwords.escape(w) }].join(" ")
    end

    def self.usage(program, err, message)
      err.puts "#{program}: #{message}"
      err.puts "usage: #{help(program).lines.first.strip}"
      2
    end

    def self.refuse(err, program, message)
      err.puts "#{program}: #{message}"
      1
    end
  end
end
