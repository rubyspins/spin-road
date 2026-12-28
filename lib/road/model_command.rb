# frozen_string_literal: true

# `road generate model NAME --table TABLE [--db PATH] [--type COL:TYPE]... [--dry-run]`
# and `road db check [--db PATH]`: optional Road CLI adapter over `spinoff/model_emitter`.
#
# Loaded on demand from the app bundle; never required by an app or during a native build.
# Shares the (name, type, null, default, limit) column descriptor with Road::ResourceField
# and Spinoff::ModelEmitter.
require "fileutils"
require_relative "resource_field"

class Road
  module ModelCommand
    NAME = /\A[a-z][a-z0-9_]{0,39}\z/
    TABLE = /\A[a-z_][a-z0-9_]{0,63}\z/
    RESERVED = %w[
      road spinoff spin_off rack puma sqlite3 json test app bin db build lib config server
      object kernel class module string integer float boolean date datetime time hash array
      views routes models record model
    ].freeze

    def self.help(program = "road generate model")
      <<~TEXT
        #{program} NAME --table TABLE [--db PATH] [--type COL:TYPE]... [--dry-run]
          In an app made by road new (run it in the app's directory): introspects TABLE in the
          app's migrated SQLite database read-only and emits or updates literal Spinoff::Model
          declarations in models/NAME.rb, preserving custom validation, associations and hooks.
          Requires the spin-off gem's spinoff/model_emitter. --dry-run prints the result and
          writes nothing. --type COL:TYPE resolves ambiguous SQLite columns (for example
          --type tags:json).
      TEXT
    end

    def self.check_help(program = "road db check")
      <<~TEXT
        #{program} [--db PATH]
          In an app made by road new (run it in the app's directory): opens the existing SQLite
          database read-only and checks every model in models/*.rb for schema drift (missing
          tables, added/dropped columns, nullability, types, limits, defaults and primary keys).
          Never creates or migrates the database and never modifies any file.
      TEXT
    end

    def self.camel(name) = name.split("_").map(&:capitalize).join

    def self.run(argv, program = "road generate model", out = $stdout, err = $stderr)
      dry = false
      table = nil
      db_path = nil
      type_overrides = {}
      positional = []
      args = argv.dup

      until args.empty?
        arg = args.shift
        case arg
        when "-h", "--help"
          out.print help(program)
          return 0
        when "--dry-run"
          dry = true
        when "--table"
          table = args.shift
          if table.nil? || table.start_with?("-")
            err.puts "road: --table needs a SQLite table name (for example --table articles)"
            return 2
          end
        when /\A--table=(.*)\z/
          table = Regexp.last_match(1)
        when "--db"
          db_path = args.shift
          if db_path.nil? || db_path.start_with?("-")
            err.puts "road: --db needs a SQLite database path"
            return 2
          end
        when /\A--db=(.*)\z/
          db_path = Regexp.last_match(1)
        when "--type"
          spec = args.shift
          return refuse(err, "--type needs COL:TYPE (for example --type tags:json)", 2) unless spec && spec.include?(":")

          col, kind = spec.split(":", 2)
          type_overrides[col] = kind.to_sym
        when /\A--type=/
          col, kind = arg.delete_prefix("--type=").split(":", 2)
          return refuse(err, "--type needs COL:TYPE (for example --type tags:json)", 2) if col.to_s.empty? || kind.to_s.empty?

          type_overrides[col] = kind.to_sym
        when /\A-/
          err.puts "road: unknown option #{arg}"
          err.puts "road: usage: #{help(program).lines.first.strip}"
          return 2
        else
          positional << arg
        end
      end

      name = positional.shift
      if name.nil? || !positional.empty? || table.nil? || table.empty?
        err.puts "road: usage: #{help(program).lines.first.strip}"
        return 2
      end
      unless NAME.match?(name)
        return refuse(err, "a model name is singular lowercase letters, digits and _, starting with a letter, up to 40 (got #{name.inspect})", 2)
      end
      return refuse(err, "model name #{name.inspect} is reserved: choose another", 2) if RESERVED.include?(name)
      return refuse(err, "a table name is lowercase letters, digits and _ (got #{table.inspect})", 2) unless TABLE.match?(table)

      generate(
        name, table:, db_path:, type_overrides:,
        dry:, out:, err:
      )
    end

    def self.generate(name, table:, db_path: nil, type_overrides: {}, dry: false, out: $stdout, err: $stderr)
      dir = Dir.pwd
      app_info, problem = detect_app(dir)
      return refuse(err, problem) if problem

      emitter, load_problem = load_emitter("road generate model #{name} --table #{table}")
      return refuse(err, load_problem) if load_problem

      resolved_db = resolve_db_path(dir, app_info, db_path)
      class_name = camel(name)
      model_path = File.join(dir, "models", "#{name}.rb")
      existed = File.file?(model_path)

      begin
        # Introspect first so we can render with Road's starter class layout (`def self.db = App.db`)
        # when creating a new file, or preserve existing custom code when updating.
        if existed
          result = emitter.emit(
            db_or_path: resolved_db,
            table:,
            class_name:,
            path: model_path,
            superclass: "Spinoff::Model",
            require_line: nil,
            type_overrides:,
            dry_run: dry,
            migrate_command: "road db migrate"
          )
        else
          schema = emitter.introspect(
            resolved_db, table,
            type_overrides:,
            migrate_command: "road db migrate"
          )
          unless schema.valid?
            schema.errors.each { |msg| err.puts "road: #{msg}" }
            return 1
          end
          # Validate shared column descriptor round-trip with Road::ResourceField
          schema.columns.each do |col|
            next if col.unsupported?

            Road::ResourceField.from_descriptor(col)
          end
          content = render_starter_model(class_name, app_info[:module_name], emitter.render_declarations(schema, indent: "  ", include_markers: true))
          unless dry
            FileUtils.mkdir_p(File.dirname(model_path))
            File.write(model_path, content)
          end
          result = emitter::EmitResult.new(
            table: table.to_s, class_name:, content:,
            changed: true, wrote: !dry, dry_run: dry,
            schema:, warnings: schema.warnings, errors: []
          )
        end
      rescue emitter::Error, ArgumentError => e
        return refuse(err, e.message)
      end

      unless result.ok?
        result.errors.each { |msg| err.puts "road: #{msg}" }
        return 1
      end

      result.warnings.each { |msg| err.puts "road: warning: #{msg}" }

      rel_path = File.join("models", "#{name}.rb")
      verb = if dry
               if existed
                 result.changed ? "would update" : "unchanged"
               else
                 "would create"
               end
             elsif existed
               result.changed ? "update" : "unchanged"
             else
               "create"
             end
      out.puts "#{verb} #{rel_path}"
      if dry
        out.puts result.content
      elsif !existed
        out.puts "next: require_relative #{rel_path.delete_suffix(".rb").inspect} in app.rb"
      end
      0
    end

    # `road db check [--db PATH]`: strictly read-only schema drift check over models/*.rb.
    def self.check(argv, program = "road db check", out = $stdout, err = $stderr)
      db_path = nil
      args = argv.dup
      until args.empty?
        arg = args.shift
        case arg
        when "-h", "--help"
          out.print check_help(program)
          return 0
        when "--db"
          db_path = args.shift
          if db_path.nil? || db_path.start_with?("-")
            err.puts "road: --db needs a SQLite database path"
            return 2
          end
        when /\A--db=(.*)\z/
          db_path = Regexp.last_match(1)
        else
          err.puts "road: usage: #{check_help(program).lines.first.strip}"
          return 2
        end
      end

      dir = Dir.pwd
      app_info, problem = detect_app(dir)
      return refuse(err, problem) if problem

      emitter, load_problem = load_emitter("road db check")
      return refuse(err, load_problem) if load_problem

      resolved_db = resolve_db_path(dir, app_info, db_path)
      model_files = Dir.glob(File.join(dir, "models", "*.rb")).sort

      begin
        # Always verify the database exists read-only first, even if models/ is empty.
        db, owned = emitter.open_readonly(resolved_db, migrate_command: "road db migrate")
        db.close if owned
      rescue emitter::Error => e
        return refuse(err, e.message)
      end

      if model_files.empty?
        out.puts "db check: ok (no model files in models/)"
        return 0
      end

      begin
        result = emitter.check_files(model_files, db_or_path: resolved_db, migrate_command: "road db migrate")
      rescue emitter::Error => e
        return refuse(err, e.message)
      end

      result.warnings.each { |msg| err.puts "road: warning: #{msg}" }
      if result.ok?
        out.puts "db check: ok (#{result.checked_tables.size} table(s): #{result.checked_tables.join(", ")})"
        0
      else
        result.problems.each { |msg| err.puts "road: drift: #{msg}" }
        1
      end
    end

    def self.render_starter_model(class_name, app_module, declarations)
      <<~RUBY
        # frozen_string_literal: true

        # #{class_name}: editable Spinoff::Model.
        # Columns stay literal so CRuby and Spinel native builds share the same file.
        class #{class_name} < Spinoff::Model
          def self.db = #{app_module}.db

        #{declarations}
        end
      RUBY
    end

    def self.detect_app(dir)
      app_path = File.join(dir, "app.rb")
      return [nil, "no app.rb here: run this in the directory of an app made by road new"] unless File.file?(app_path)

      source = File.read(app_path, encoding: "UTF-8").scrub
      mod = source[/^\s*module\s+([A-Z][A-Za-z0-9_]*)\b/, 1]
      return [nil, "could not find the app module in app.rb"] unless mod

      env_var = source[/ENV\.fetch\(\s*["']([A-Z0-9_]+)["']\s*,\s*["']([^"']+)["']\s*\)/, 1]
      default_db = source[/ENV\.fetch\(\s*["']([A-Z0-9_]+)["']\s*,\s*["']([^"']+)["']\s*\)/, 2]
      [{ module_name: mod, db_env: env_var, default_db: default_db || "#{mod.downcase}.sqlite3" }, nil]
    end

    def self.resolve_db_path(dir, app_info, explicit)
      raw = if explicit && !explicit.empty?
              explicit
            elsif app_info[:db_env] && ENV[app_info[:db_env]] && !ENV[app_info[:db_env]].empty?
              ENV[app_info[:db_env]]
            else
              app_info[:default_db]
            end
      File.expand_path(raw, dir)
    end

    def self.load_emitter(retry_cmd)
      require "spinoff/model_emitter"
      [Spinoff::ModelEmitter, nil]
    rescue LoadError
      [nil, "spinoff/model_emitter is not available in this bundle: update the spin-off gem (bundle update spin-off) and retry `#{retry_cmd}`"]
    end

    def self.refuse(err, message, status = 1)
      err.puts "road: #{message}"
      status
    end
  end
end
