# frozen_string_literal: true

# `road generate resource NAME FIELD:TYPE... [--html] [--dry-run]`: generates an editable
# CRUD resource in an app made by `road new`: a numbered Spinoff migration, a Spinoff::Model
# with literal columns and explicit permitted fields, mounted Road routes (JSON by default,
# or HTML forms using Road views and CSRF with --html), and CRuby + native tests.
# Preflights every destination and writes every file atomically through Road::FileBatch.
# CRuby only, never required by an app.
require "json"
require_relative "file_batch"
require_relative "migration_plan"
require_relative "resource_field"
require_relative "resource_templates"
require_relative "template"

class Road
  module ResourceCommand
    NAME = /\A[a-z][a-z0-9_]{0,39}\z/
    RESERVED = %w[
      road spinoff spin_off rack puma sqlite3 json test app bin db build lib config server
      object kernel class module string integer float boolean date datetime time hash array
      views routes models record model
    ].freeze

    def self.help(program = "road generate resource")
      <<~TEXT
        #{program} NAME FIELD:TYPE... [--plural PLURAL] [--html] [--dry-run]
          In an app made by road new (run it in the app's directory): adds a numbered Spinoff
          migration, a Spinoff::Model under models/, mounted routes under routes/, and tests
          under test/ (run by road test on CRuby and natively), and mounts the routes in app.rb.
          NAME is singular snake_case (for example article -> articles; pass --plural for
          irregular names such as person --plural people). Supported types:
          #{ResourceField::TYPES.join(", ")} (add :optional for nullable, for example summary:text:optional).
          --html generates HTML forms using Road views (views/ and views.rb) and CSRF protection
          instead of JSON routes. --dry-run lists every change and writes nothing. Generated write
          routes have no authorization: add an app filter before exposing them.
      TEXT
    end

    def self.pluralize(name)
      return "#{name}es" if name.match?(/(?:s|x|z|ch|sh)\z/)
      return "#{name[0..-2]}ies" if name.match?(/[^aeiou]y\z/)

      "#{name}s"
    end

    def self.camel(name) = name.split("_").map(&:capitalize).join

    def self.run(argv, program = "road generate resource", out = $stdout, err = $stderr)
      dry = false
      html = false
      plural = nil
      positional = []
      args = argv.dup
      until args.empty?
        arg = args.shift
        case arg
        when "-h", "--help"
          out.print help(program)
          return 0
        when "--dry-run" then dry = true
        when "--html" then html = true
        when "--plural"
          plural = args.shift
          if plural.nil? || plural.start_with?("-")
            err.puts "road: --plural needs a plural name (for example --plural people)"
            return 2
          end
        when /\A--plural=(.*)\z/
          plural = Regexp.last_match(1)
        when /\A-/
          err.puts "road: unknown option #{arg}"
          err.puts "road: usage: #{help(program).lines.first.strip}"
          return 2
        else
          positional << arg
        end
      end

      name = positional.shift
      if name.nil?
        err.puts "road: usage: #{help(program).lines.first.strip}"
        return 2
      end
      unless NAME.match?(name)
        err.puts "road: a resource name is singular lowercase letters, digits and _, starting with a letter, up to 40 (got #{name.inspect})"
        return 2
      end
      if RESERVED.include?(name)
        err.puts "road: resource name #{name.inspect} is reserved: choose another"
        return 2
      end
      if plural
        unless NAME.match?(plural)
          err.puts "road: --plural must be lowercase letters, digits and _, starting with a letter, up to 40 (got #{plural.inspect})"
          return 2
        end
        if RESERVED.include?(plural)
          err.puts "road: --plural #{plural.inspect} is reserved: choose another"
          return 2
        end
      end
      fields, problem = ResourceField.parse_all(positional)
      if problem
        err.puts "road: #{problem}"
        return 2
      end

      generate(name, fields, plural:, html:, dry:, out:, err:)
    end

    def self.generate(name, fields, html:, dry:, out:, err:, plural: nil)
      dir = File.join("db", "migrations")
      index = File.join("db", "migrations.rb")
      app_path = "app.rb"
      return refuse(err, "no #{index} here: run this in the directory of an app made by road new") unless File.file?(index)
      return refuse(err, "cannot read #{index}: check its permissions") unless File.readable?(index)
      return refuse(err, "no #{app_path} here: run this in the directory of an app made by road new") unless File.file?(app_path)
      return refuse(err, "cannot read #{app_path}: check its permissions") unless File.readable?(app_path)

      File.open(index, "r:UTF-8") do |file|
        file.flock(File::LOCK_EX)
        return refuse(err, "#{index} changed during generation: retry the command") unless File.identical?(file, index)

        plan_and_write(name, fields, plural:, html:, dry:, dir:, index:,
          index_text: file.read, app_path:, out:, err:)
      end
    rescue SystemCallError, IOError => e
      refuse(err, "cannot inspect app files (#{e.message}): check directory permissions")
    end

    def self.plan_and_write(name, fields, html:, dry:, dir:, index:, index_text:, app_path:, out:, err:, plural: nil)
      plural ||= pluralize(name)
      model_class = camel(name)
      routes_class = "#{camel(plural)}Routes"
      migration_name = "create_#{plural}"

      plan, problem = MigrationPlan.make(migration_name, index_text, dir:, index:)
      return refuse(err, problem) if problem

      app_text = File.read(app_path, encoding: "UTF-8")
      app_info, problem = inspect_app(app_text, name:, plural:,
        model_class:, routes_class:)
      return refuse(err, problem) if problem

      model_path = File.join("models", "#{name}.rb")
      routes_path = File.join("routes", "#{plural}.rb")
      test_path = File.join("test", "#{plural}_test.rb")

      needed_dirs = []
      needed_dirs << dir if plan.make_dir?
      needed_dirs.concat(%w[models routes test])
      needed_dirs.concat(["views", File.join("views", plural)]) if html
      needed_dirs.each do |d|
        return refuse(err, "#{d} is a file, not a directory: move it away, then run this again") if File.exist?(d) && !File.directory?(d)
      end

      creates = []
      creates << [plan.path, ResourceTemplates.render_migration(plan, plural, fields)]
      creates << [model_path, ResourceTemplates.render_model(model_class, plural, app_info[:app_module], fields, html:)]
      creates << [routes_path,
                  if html
                    ResourceTemplates.render_html_routes(routes_class, model_class, plural,
                      fields)
                  else
                    ResourceTemplates.render_json_routes(routes_class, model_class, plural)
                  end]
      creates << [test_path,
                  if html
                    ResourceTemplates.render_html_test(model_class, plural, app_info,
                      fields)
                  else
                    ResourceTemplates.render_json_test(model_class, plural, app_info, fields)
                  end]

      views_replace = nil
      if html
        return refuse(err, "views.rb is a directory, not a file: move it away, then run this again") if File.directory?("views.rb")

        layout_path = File.join("views", "layout.erb")
        new_views = {
          File.join(plural, "index.erb") => ResourceTemplates.render_index_erb(model_class, plural, fields),
          File.join(plural, "show.erb") => ResourceTemplates.render_show_erb(model_class, plural, fields),
          File.join(plural, "form.erb") => ResourceTemplates.render_form_erb(plural, fields)
        }
        new_views["layout.erb"] = ResourceTemplates.render_layout_erb(app_info[:app_module]) unless File.exist?(layout_path)
        new_views.keys.sort.each do |rel|
          creates << [File.join("views", rel), new_views[rel]]
        end
        compiled_views, problem = compile_views_with(new_views)
        return refuse(err, problem) if problem

        if File.exist?("views.rb")
          views_replace = ["views.rb", File.read("views.rb", encoding: "UTF-8"), compiled_views]
        else
          creates << ["views.rb", compiled_views]
        end
      end

      existing = creates.map(&:first).select { |path| File.exist?(path) }
      return refuse(err, "destination already exists: #{existing.join(", ")}. Remove or rename it before running again") unless existing.empty?

      new_app_text = patch_app(app_text, app_info, name:, plural:,
        routes_class:, html:)

      dirs_to_create = needed_dirs.reject { |d| File.directory?(d) }
      report = lambda do |verb_create, verb_update|
        dirs_to_create.each { |d| out.puts "#{verb_create} #{d}/" }
        creates.each { |path, _| out.puts "#{verb_create} #{path}" }
        out.puts "#{verb_update} #{index}: #{plan.line.strip}"
        out.puts "#{verb_update} #{app_path}: mount \"/#{plural}\", #{routes_class}"
        out.puts "#{verb_update} views.rb" if views_replace
      end
      if dry
        report.call("would create", "would update")
        return 0
      end

      batch = FileBatch.new
      dirs_to_create.each { |d| batch.mkdir(d) }
      creates.each { |path, text| batch.create(path, text) }
      batch.replace(index, index_text, plan.index_text)
      batch.replace(app_path, app_text, new_app_text)
      batch.replace(*views_replace) if views_replace
      begin
        batch.commit
      rescue FileBatch::Changed, SystemCallError, IOError => e
        return refuse(err, "could not write resource (#{e.message}); nothing changed. Check file permissions, then run this again")
      end
      report.call("create", "update")
      out.puts "next: road db migrate && road test"
      0
    end

    def self.refuse(err, message, status = 1)
      err.puts "road: #{message}"
      status
    end

    # Reads app.rb to locate the app module (holding .db), the Road subclass, its DB env var,
    # and checks for collisions with the resource being generated.
    def self.inspect_app(text, name:, plural:, model_class:, routes_class:)
      return [nil, "app.rb must be UTF-8: fix its encoding"] unless text.valid_encoding?

      app_module = text[/^module ([A-Z][A-Za-z0-9_]*)\b/, 1]
      unless app_module && text.match?(/^\s*def self\.db\b/)
        return [nil, "app.rb must define an app module with `def self.db` (as road new writes it)"]
      end

      app_class = text[/^class ([A-Z][A-Za-z0-9_]*) < Road\b/, 1]
      return [nil, "app.rb must define `class <Name> < Road` (as road new writes it)"] unless app_class
      if model_class == app_module || model_class == app_class || model_class == "Views"
        return [nil, "resource class #{model_class} clashes with #{app_module}/#{app_class}/Views: choose another name"]
      end
      if routes_class == app_module || routes_class == app_class || routes_class == "Views"
        return [nil, "routes class #{routes_class} clashes with #{app_module}/#{app_class}/Views: choose another name"]
      end
      if text.match?(%r{^\s*(?:mount|on)\s+["']/#{Regexp.escape(plural)}["']})
        return [nil, "app.rb already routes /#{plural}: choose another resource name"]
      end
      if text.include?(%(require_relative "models/#{name}")) || text.include?(%(require_relative "routes/#{plural}"))
        return [nil, "app.rb already requires #{name}/#{plural}: remove it or choose another name"]
      end

      db_env = text[/ENV\.fetch\(\s*["']([A-Z][A-Z0-9_]+)["']/, 1] || "#{app_module.upcase}_DB"
      [{ app_module:, app_class:, db_env: }, nil]
    end

    # Inserts literal requires, optional sessions setup and `mount "/<plural>", <RoutesClass>`
    # into app.rb without disturbing user edits.
    def self.patch_app(text, app_info, name:, plural:, routes_class:, html:)
      lines = text.lines
      app_class_idx = lines.index { |l| l.match?(/^class #{Regexp.escape(app_info[:app_class])} < Road\b/) }

      top_reqs = ['require "spinoff/model"']
      if html
        top_reqs << 'require "road/session"'
        top_reqs << 'require "road/forms"'
        top_reqs << 'require_relative "views"'
      end
      missing_top = top_reqs.reject { |req| lines.any? { |l| l.strip == req } }
      unless missing_top.empty?
        first_def = lines.index { |l| l.match?(/^(?:module|class)\s+/) } || app_class_idx
        last_req = (0...first_def).to_a.reverse.find { |i| lines[i].match?(/^require(?:_relative)?\s+/) }
        insert_at = last_req ? last_req + 1 : 0
        lines.insert(insert_at, *missing_top.map { |r| "#{r}\n" })
      end

      app_class_idx = lines.index { |l| l.match?(/^class #{Regexp.escape(app_info[:app_class])} < Road\b/) }
      res_reqs = [%(require_relative "models/#{name}"\n), %(require_relative "routes/#{plural}"\n)]
      # Attach to an existing resource require block right above class, or open one with a blank line.
      prev = app_class_idx - 1
      prev -= 1 while prev >= 0 && lines[prev].strip.empty?
      if prev >= 0 && lines[prev].match?(%r{\Arequire_relative "routes/})
        lines.insert(prev + 1, *res_reqs)
      else
        lines.insert(app_class_idx, *res_reqs, "\n")
      end

      app_class_idx = lines.index { |l| l.match?(/^class #{Regexp.escape(app_info[:app_class])} < Road\b/) }
      class_end_idx = ((app_class_idx + 1)...lines.length).find { |i| lines[i].match?(/^end\b/) } || lines.length - 1
      class_body = lines[app_class_idx..class_end_idx]

      if html && class_body.none? { |l| l.match?(/^\s*(?:sessions|server_sessions)\b/) }
        session_lines = [
          "  # Set SESSION_SECRET (>= 32 bytes) in production.\n",
          "  sessions secret: ENV.fetch(\"SESSION_SECRET\", \"development-only-change-SESSION_SECRET-in-production\")\n",
          "\n"
        ]
        lines.insert(app_class_idx + 1, *session_lines)
        class_end_idx += session_lines.length
      end

      not_found_idx = ((app_class_idx + 1)...class_end_idx).find { |i| lines[i].match?(/^\s*not_found\b/) }
      anchor = not_found_idx || class_end_idx
      mount_line = %(  mount "/#{plural}", #{routes_class}\n)
      prev = anchor - 1
      prev -= 1 while prev > app_class_idx && lines[prev].strip.empty?
      if prev > app_class_idx && lines[prev].match?(/^\s*mount\s+/)
        lines.insert(prev + 1, mount_line)
      else
        insertion = []
        insertion << "\n" if prev > app_class_idx && anchor == prev + 1
        insertion << mount_line
        insertion << "\n" if not_found_idx && lines[anchor - 1].strip != ""
        lines.insert(anchor, *insertion)
      end

      lines.join
    end

    def self.compile_views_with(new_views)
      sources = {}
      if File.directory?("views")
        Dir.glob("**/*.erb", base: "views").sort.each do |rel|
          sources[rel] = File.read(File.join("views", rel), encoding: "UTF-8")
        end
      end
      new_views.each { |rel, text| sources[rel] = text }
      [Template.compile_sources(sources, "views", "Views"), nil]
    rescue ArgumentError => e
      [nil, "cannot compile views (#{e.message})"]
    end
  end
end
