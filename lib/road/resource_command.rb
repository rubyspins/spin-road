# `road generate resource NAME FIELD:TYPE... [--html] [--dry-run]`: generates an editable
# CRUD resource in an app made by `road new`: a numbered Spinoff migration, a Spinoff::Model
# with literal columns and explicit permitted fields, mounted Road routes (JSON by default,
# or HTML forms using Road views and CSRF with --html), and CRuby + native tests.
# Preflights every destination and writes every file atomically through Road::FileBatch.
# CRuby only, never required by an app.
require "json"
require_relative "app_file"
require_relative "controller_templates"
require_relative "file_batch"
require_relative "migration_plan"
require_relative "resource_access"
require_relative "resource_field"
require_relative "resource_lists"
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

    SESSION_LINES = [
      "  # Set SESSION_SECRET (32 bytes or more) in production. Without it every start makes its own, which ends all sessions.\n",
      "  sessions secret: ENV.fetch(\"SESSION_SECRET\") { SecureRandom.hex(32) }\n"
    ].freeze
    # What Road wrote up to 0.16: a secret anyone can read.
    OLD_SESSION_LINES = [
      "  # Set SESSION_SECRET (>= 32 bytes) in production.\n",
      "  sessions secret: ENV.fetch(\"SESSION_SECRET\", \"development-only-change-SESSION_SECRET-in-production\")\n"
    ].freeze

    def self.help(program = "road generate resource")
      <<~TEXT
        #{program} NAME FIELD:TYPE... [--plural PLURAL] [--html] [--controller] [--access KIND] [--filter FIELDS] [--sort FIELDS] [--dry-run]
          In an app made by road new (run it in the app's directory): adds a numbered Spinoff
          migration, a Spinoff::Model under models/, mounted routes under routes/, and tests
          under test/ (run by road test on CRuby and natively), and mounts the routes in app.rb.
          NAME is singular snake_case (for example article -> articles; pass --plural for
          irregular names such as person --plural people). Supported types:
          #{ResourceField::TYPES.join(", ")} (add :optional for nullable, for example summary:text:optional).
          --html generates HTML forms using Road views (views/ and views.rb) and CSRF protection
          instead of JSON routes. --controller writes a controller, in the style of Rails, in place of
          routes with blocks. --access says who may use the routes: public (everyone, the
          default), signed-in, or owner (people see and change their own records only). The last
          two need road generate authentication first. --filter and --sort let the list be narrowed
          and ordered by these fields, as in ?published=true&sort=-title. --dry-run lists every
          change and writes nothing.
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
      controller = false
      plural = nil
      access = nil
      filters = []
      sorts = []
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
        when "--controller" then controller = true
        when "--plural"
          plural = args.shift
          if plural.nil? || plural.start_with?("-")
            err.puts "road: --plural needs a plural name (for example --plural people)"
            return 2
          end
        when /\A--plural=(.*)\z/
          plural = Regexp.last_match(1)
        when "--access", /\A--access=/
          access = arg.include?("=") ? arg.split("=", 2).last : args.shift
          unless ResourceAccess::KINDS.include?(access)
            err.puts "road: --access is one of #{ResourceAccess::KINDS.join(", ")} (got #{access.inspect})"
            return 2
          end
        when "--filter", /\A--filter=/, "--sort", /\A--sort=/
          option, value = arg.include?("=") ? arg.split("=", 2) : [arg, args.shift]
          names = value.to_s.split(",").uniq
          if names.empty? || value.start_with?("-")
            err.puts "road: #{option} needs the names of fields (for example #{option} title,year)"
            return 2
          end
          (option == "--filter" ? filters : sorts).concat(names)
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
      problem ||= ControllerTemplates.problem(plural || pluralize(name), html:) if controller
      if problem
        err.puts "road: #{problem}"
        return 2
      end

      lists = ResourceLists.new(filters.uniq, sorts.uniq)
      problem = lists.choose(fields)
      if problem
        err.puts "road: #{problem}"
        return 2
      end

      generate(name, fields, plural:, html:, controller:, access:, lists:, dry:, out:, err:)
    end

    def self.generate(name, fields, html:, dry:, out:, err:, controller: nil, plural: nil, access: nil, lists: ResourceLists.new([], []))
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

        plan_and_write(name, fields, plural:, html:, controller:, access:, lists:, dry:, dir:, index:,
          index_text: file.read, app_path:, out:, err:)
      end
    rescue SystemCallError, IOError => e
      refuse(err, "cannot inspect app files (#{e.message}): check directory permissions")
    end

    def self.plan_and_write(name, fields, html:, controller:, dry:, dir:, index:, index_text:, app_path:, out:, err:, lists:, plural: nil,
                            access: nil)
      plural ||= pluralize(name)
      model_class = camel(name)
      routes_class = controller ? Controllers::Names.controller(plural) : "#{camel(plural)}Routes"
      migration_name = "create_#{plural}"
      access = ResourceAccess.new(access, model_class, plural, html:)

      plan, problem = MigrationPlan.make(migration_name, index_text, dir:, index:)
      return refuse(err, problem) if problem

      app_text = File.read(app_path, encoding: "UTF-8")
      app, problem = AppFile.read(app_text)
      problem ||= conflict(app, name:, plural:, model_class:, routes_class:) || access.problem(app, fields)
      return refuse(err, problem) if problem

      app_info = app.names

      model_path = File.join("models", "#{name}.rb")
      routes_path = controller ? File.join("controllers", "#{plural}_controller.rb") : File.join("routes", "#{plural}.rb")
      test_path = File.join("test", "#{plural}_test.rb")

      needed_dirs = []
      needed_dirs << dir if plan.make_dir?
      needed_dirs.concat(["models", File.dirname(routes_path), "test"])
      needed_dirs.concat(["views", File.join("views", plural)]) if html
      needed_dirs << File.join("views", "layouts") if html && controller
      needed_dirs.each do |d|
        return refuse(err, "#{d} is a file, not a directory: move it away, then run this again") if File.exist?(d) && !File.directory?(d)
      end

      creates = []
      creates << [plan.path, ResourceTemplates.render_migration(plan, plural, fields, access, lists)]
      model = ResourceTemplates.render_model(model_class, plural, app_info[:app_module], fields, html:)
      model = access.owned_model(lists.model(model))
      creates << [model_path, controller ? ControllerTemplates.model(model) : model]
      base = File.join("controllers", "application_controller.rb")
      creates << [base, ControllerTemplates.application_controller] if controller && !File.exist?(base)
      creates << [routes_path,
                  if controller
                    html ? ControllerTemplates.html_controller(access, lists) : ControllerTemplates.controller(access, fields, lists)
                  else
                    routes = if html
                               ResourceTemplates.render_html_routes(routes_class, model_class, plural, fields)
                             else
                               ResourceTemplates.render_json_routes(routes_class, model_class, plural)
                             end
                    access.routes(lists.routes(routes, model_class, html:))
                  end]
      creates << [test_path,
                  if !access.public?
                    access_test = access.test(app, fields)
                    controller && !html ? ControllerTemplates.access_test(access_test, access) : access_test
                  elsif html
                    ResourceTemplates.render_html_test(model_class, plural, app_info,
                      fields)
                  else
                    json_test = ResourceTemplates.render_json_test(model_class, plural, app_info, fields)
                    controller ? ControllerTemplates.test(json_test, plural) : json_test
                  end]

      creates << [File.join("test", "#{plural}_list_test.rb"), lists.test(app, access, fields)] unless lists.none?

      views_replace = nil
      if html
        return refuse(err, "views.rb is a directory, not a file: move it away, then run this again") if File.directory?("views.rb")

        index_view = lists.index_view(ResourceTemplates.render_index_erb(model_class, plural, fields), plural)
        show_view = ResourceTemplates.render_show_erb(model_class, plural, fields)
        form_view = ResourceTemplates.render_form_erb(plural, fields)
        if controller
          new_views = ControllerTemplates.views(access, app_info[:app_module], index: index_view, show: show_view, form: form_view)
          new_views.delete("layouts/application.erb") if Template.exist?("views/layouts/application")
        else
          new_views = { File.join(plural, "index.erb") => index_view, File.join(plural, "show.erb") => show_view,
                        File.join(plural, "form.erb") => form_view }
          new_views["layout.erb"] = ResourceTemplates.render_layout_erb(app_info[:app_module]) unless Template.exist?("views/layout")
        end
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

      new_app_text = controller ? add_controller(app, name, access) : edit_app(app, name:, plural:, routes_class:, html:)
      route = controller ? "resources :#{plural}" : "mount \"/#{plural}\", #{routes_class}"

      dirs_to_create = needed_dirs.reject { |d| File.directory?(d) }
      report = lambda do |verb_create, verb_update|
        dirs_to_create.each { |d| out.puts "#{verb_create} #{d}/" }
        creates.each { |path, _| out.puts "#{verb_create} #{path}" }
        out.puts "#{verb_update} #{index}: #{plan.line.strip}"
        out.puts "#{verb_update} #{app_path}: #{route}"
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
      note = access.note(app)
      out.puts note if note
      out.puts "next: road db migrate && road test"
      0
    end

    def self.refuse(err, message, status = 1)
      err.puts "road: #{message}"
      status
    end

    # Why app cannot take this resource, or nil.
    def self.conflict(app, name:, plural:, model_class:, routes_class:)
      taken = [app.app_module, app.app_class, "Views"]
      clash = "clashes with #{app.app_module}/#{app.app_class}/Views: choose another name"
      return "resource class #{model_class} #{clash}" if taken.include?(model_class)
      return "routes class #{routes_class} #{clash}" if taken.include?(routes_class)
      return "app.rb already routes /#{plural}: choose another resource name" if app.routes?("/#{plural}")
      return unless app.requires?("models/#{name}") || app.requires?("routes/#{plural}") || app.requires?("controllers/#{plural}_controller")

      "app.rb already requires #{name}/#{plural}: remove it or choose another name"
    end

    # Adds the resource to app.rb: requires, sessions for the forms when there are none, and the mount.
    def self.edit_app(app, name:, plural:, routes_class:, html:)
      requires = ['require "spinoff/model"', 'require "road/pagination"']
      requires.push('require "road/session"', 'require "road/forms"', 'require_relative "views"') if html
      app.add_top_requires(requires)
      app.add_class_requires(["models/#{name}", "routes/#{plural}"])
      app.add_class_lines(SESSION_LINES) if html && !app.sessions?
      app.add_mount("/#{plural}", routes_class)
      app.text
    end

    # Adds a resource with a controller to app.rb: requires, sessions for the forms, and its routes.
    def self.add_controller(app, name, access)
      requires = ['require "spinoff/model"', 'require "road/pagination"', 'require "road/controllers"']
      requires.push('require "road/session"', 'require "road/forms"', 'require_relative "views"') if access.html
      app.add_top_requires(requires)
      files = ["models/#{name}", "controllers/#{access.plural}_controller"]
      files.unshift("controllers/application_controller") unless app.requires?("controllers/application_controller")
      app.add_class_requires(files)
      app.add_class_lines(SESSION_LINES) if access.html && !app.sessions?
      app.add_route(ControllerTemplates.app_lines(access.plural, access).join)
      app.text
    end

    def self.compile_views_with(new_views)
      [Template.compile_sources(Template.sources("views").merge(new_views)), nil]
    rescue ArgumentError => e
      [nil, "cannot compile views (#{e.message})"]
    end
  end
end
