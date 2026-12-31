# `road generate authentication [--no-sign-up] [--dry-run]`: adds accounts and sign-in to an app
# made by `road new`, as code the app owns. Checks everything first and writes every file or
# none (Road::FileBatch). CRuby only, never required by an app.
require_relative "app_file"
require_relative "app_generator"
require_relative "authentication_templates"
require_relative "migration_plan"
require_relative "resource_command"
require_relative "resource_templates"

class Road
  class AuthenticationCommand < AppGenerator
    USAGE = "road generate authentication [--no-sign-up] [--dry-run]"
    FLAGS = %w[--no-sign-up --dry-run].freeze
    TOP_REQUIRES = ['require "spinoff/model"', 'require "road/sqlite_sessions"', 'require "road/password"',
                    'require "road/rate_limit"', 'require "road/forms"', 'require_relative "views"'].freeze
    MOUNTS = { "/session" => "SessionRoutes", "/account" => "AccountRoutes", "/sign-up" => "SignUpRoutes" }.freeze
    CLI_DEFAULT = /^cli\.default\(/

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

    def initialize(argv, out)
      super
      @sign_up = !argv.include?("--no-sign-up")
    end

    private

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
      plan_views(with_layout(templates.views, app))
      check_free
      @replaces << [INDEX, index_text, migration.index_text]
      plan_server(templates.command)
      @replaces << ["app.rb", app_text, edit_app(app)]
    end

    def with_layout(views, app)
      return views if File.exist?("views/layout.erb")

      views.merge("layout.erb" => ResourceTemplates.render_layout_erb(app.app_module))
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
  end
end
