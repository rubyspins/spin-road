# frozen_string_literal: true

# `road generate authentication [--no-sign-up] [--dry-run]`: adds accounts and sign-in to an app
# made by `road new`, as code the app owns. Checks everything first and writes every file or
# none (Road::FileBatch). CRuby only, never required by an app.
require_relative "app_file"
require_relative "authentication_templates"
require_relative "file_batch"
require_relative "migration_plan"
require_relative "resource_command"
require_relative "resource_templates"

class Road
  class AuthenticationCommand
    USAGE = "road generate authentication [--no-sign-up] [--dry-run]"
    INDEX = File.join("db", "migrations.rb")
    TOP_REQUIRES = ['require "spinoff/model"', 'require "road/sqlite_sessions"', 'require "road/password"',
                    'require "road/rate_limit"', 'require "road/forms"', 'require_relative "views"'].freeze
    MOUNTS = { "/session" => "SessionRoutes", "/account" => "AccountRoutes", "/sign-up" => "SignUpRoutes" }.freeze
    CLI_DEFAULT = /^cli\.default\(/

    class Refused < StandardError; end

    def self.help
      <<~TEXT
        #{USAGE}
          In an app made by road new (run it in the app's directory): adds accounts, with pages to
          sign up, sign in, sign out and change the password, a protected /account page, a
          create-account command and tests. Sessions are kept in the app's database, so signing
          out ends them. Existing routes stay open: docs/authentication.md shows the line that
          closes them. --no-sign-up leaves out the public sign-up page. --dry-run lists every
          change and writes nothing.
      TEXT
    end

    def self.run(argv, out = $stdout, err = $stderr)
      if ["-h", "--help"].include?(argv.first)
        out.print help
        return 0
      end
      unknown = (argv - ["--no-sign-up", "--dry-run"]).first
      if unknown
        err.puts "road: unknown argument #{unknown}", "road: usage: #{USAGE}"
        return 2
      end

      generate(argv, out, err)
    end

    def self.generate(argv, out, err)
      new(sign_up: !argv.include?("--no-sign-up"), dry: argv.include?("--dry-run"), out:).run
      0
    rescue Refused => e
      err.puts "road: #{e.message}"
      1
    rescue FileBatch::Changed, SystemCallError, IOError => e
      err.puts "road: could not write authentication (#{e.message}); nothing changed. Check file permissions, then run this again"
      1
    end
    private_class_method :generate

    def initialize(sign_up:, dry:, out:)
      @sign_up = sign_up
      @dry = dry
      @out = out
      @creates = []
      @replaces = []
    end

    def run
      [INDEX, "app.rb", "server.rb"].each do |path|
        refuse "no #{path} here: run this in the directory of an app made by road new" unless File.file?(path)
      end
      File.open(INDEX, "r:UTF-8") do |index|
        index.flock(File::LOCK_EX)
        refuse "#{INDEX} changed during generation: retry the command" unless File.identical?(index, INDEX)

        plan(index.read)
        write unless @dry
        report
      end
    end

    private

    def refuse(message) = raise(Refused, message)

    def plan(index_text)
      app_text = read("app.rb")
      app, problem = AppFile.read(app_text)
      refuse problem if problem
      check_app(app)
      migration, problem = MigrationPlan.make("create_accounts", index_text)
      refuse problem if problem

      templates = AuthenticationTemplates.new(app, sign_up: @sign_up)
      @creates << [migration.path, templates.migration(migration)]
      @creates.concat(templates.files.to_a)
      plan_views(templates.views, app)
      check_free
      @replaces << [INDEX, index_text, migration.index_text]
      plan_server(templates.command)
      @replaces << ["app.rb", app_text, edit_app(app)]
    end

    def check_free
      existing = @creates.map(&:first).select { |path| File.exist?(path) }
      refuse "destination already exists: #{existing.join(", ")}. Remove or rename it before running again" unless existing.empty?
    end

    def read(path)
      text = File.read(path, encoding: "UTF-8")
      text.valid_encoding? ? text : refuse("#{path} must be UTF-8: fix its encoding")
    end

    def mounts = @sign_up ? MOUNTS : MOUNTS.except("/sign-up")

    def check_app(app)
      refuse "app.rb has accounts already (it requires models/account)" if app.requires?("models/account")
      # The lines `road generate resource --html` adds. Any other choice of sessions is the author's.
      [ResourceCommand::SESSION_LINES, ResourceCommand::OLD_SESSION_LINES].each { |lines| app.remove(lines.join) }
      refuse "app.rb already sets up sessions: remove its sessions line first (authentication keeps sessions in the database)" if app.sessions?

      taken = mounts.keys.find { |path| app.routes?(path) }
      refuse "app.rb already routes #{taken}: move it, then run this again" if taken
    end

    def plan_views(views, app)
      views["layout.erb"] = ResourceTemplates.render_layout_erb(app.app_module) unless File.exist?("views/layout.erb")
      compiled, problem = ResourceCommand.compile_views_with(views)
      refuse problem if problem

      views.sort.each { |rel, text| @creates << [File.join("views", rel), text] }
      if File.exist?("views.rb")
        @replaces << ["views.rb", read("views.rb"), compiled]
      else
        @creates << ["views.rb", compiled]
      end
    end

    def plan_server(command)
      text = read("server.rb")
      refuse "server.rb has no cli.default line (as road new writes it) to add create-account before" unless text.match?(CLI_DEFAULT)
      refuse "server.rb already has a create-account command: remove or rename it" if text.include?('"create-account"')

      @replaces << ["server.rb", text, text.sub(CLI_DEFAULT) { "#{command}#{Regexp.last_match(0)}" }]
    end

    def edit_app(app)
      app.add_top_requires(TOP_REQUIRES)
      app.add_class_requires(["models/account", "authentication", *mounts.keys.map { |path| "routes/#{path.delete("/").tr("-", "_")}" }])
      app.add_class_lines(AuthenticationTemplates::SESSION_LINES)
      mounts.each { |path, routes| app.add_mount(path, routes) }
      app.text
    end

    def directories = @creates.flat_map { |path, _| parents(File.dirname(path)) }.uniq.reject { |dir| File.directory?(dir) }
    def parents(dir) = dir == "." ? [] : [*parents(File.dirname(dir)), dir]

    def write
      batch = FileBatch.new
      @new_dirs = directories
      @new_dirs.each { |dir| batch.mkdir(dir) }
      @creates.each { |path, text| batch.create(path, text) }
      @replaces.each { |path, before, after| batch.replace(path, before, after) }
      batch.commit
    end

    def report
      created = [*(@new_dirs || directories).map { |dir| "#{dir}/" }, *@creates.map(&:first)]
      changes = created.map { |path| "create #{path}" } + @replaces.map { |path, *| "update #{path}" }
      return @out.puts(changes.map { |change| "would #{change}" }) if @dry

      @out.puts changes, "next: road db migrate && road test"
    end
  end
end
