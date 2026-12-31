# `road generate two-factor [--dry-run]`: lets people protect their account with codes from an
# authenticator app, in an app with `road generate authentication`. CRuby only, never required
# by an app.
require_relative "app_file"
require_relative "app_generator"
require_relative "authentication_command"
require_relative "migration_plan"
require_relative "two_factor_templates"

class Road
  class TwoFactorCommand < AppGenerator
    USAGE = "road generate two-factor [--dry-run]"
    FLAGS = %w[--dry-run].freeze
    MOUNTS = { "/two-factor" => "TwoFactorRoutes", "/sign-in-code" => "SignInCodeRoutes" }.freeze
    GEMS = { "spin-totp" => "~> 0.1.1" }.freeze
    TOP_REQUIRES = ['require "openssl"', 'require "securerandom"', 'require "spin_totp"'].freeze
    ACCOUNT_VIEW = "authentication/account.erb"
    SESSION = "routes/session.rb"
    SIGN_IN = /^( *)Authentication\.sign_in\(found\)$/
    COMMAND_NAME = '"turn-off-two-factor"'

    def self.help
      <<~TEXT
        #{USAGE}
          In an app with accounts (road generate authentication): adds a page where people turn on
          codes from an authenticator app, and asks for one after their password. Each code works
          once. Ten recovery codes, and a turn-off-two-factor command, help when the phone is
          lost. Adds the spin-totp gem to the Gemfile and bin/check. --dry-run lists every change
          and writes nothing.
      TEXT
    end

    private

    def plan(index_text)
      app_text = read("app.rb")
      app = checked_app(app_text)
      migration, problem = MigrationPlan.make("create_two_factor", index_text)
      refuse problem if problem

      templates = TwoFactorTemplates.new(app)
      @creates << [migration.path, templates.migration(migration)]
      @creates.concat(templates.files.to_a)
      plan_views(templates.views, account_view)
      check_free
      @replaces << [INDEX, index_text, migration.index_text]
      plan_sign_in
      plan_server(templates.command)
      @replaces << ["app.rb", app_text, edit_app(app)]
    end

    def checked_app(text)
      app, problem = AppFile.read(text)
      refuse problem if problem
      refuse "app.rb has two-factor sign-in already (it requires two_factor)" if app.requires?("two_factor")
      unless app.requires?("authentication") && app.requires?("models/account")
        refuse "app.rb has no accounts: run road generate authentication first"
      end
      taken = MOUNTS.keys.find { |path| app.routes?(path) }
      refuse "app.rb already routes #{taken}: move it, then run this again" if taken
      app
    end

    def account_view
      path = File.join("views", ACCOUNT_VIEW)
      File.exist?(path) ? { ACCOUNT_VIEW => "#{read(path).chomp}\n#{TwoFactorTemplates::ACCOUNT_LINK}" } : {}
    end

    # Without this line a password alone would still sign people in, so an app that changed it is refused.
    def plan_sign_in
      text = File.file?(SESSION) ? read(SESSION) : ""
      unless text.scan(SIGN_IN).size == 1
        refuse "#{SESSION} must have one line `Authentication.sign_in(found)` (as road generate authentication writes it) to ask for a code before"
      end

      @replaces << [SESSION, text, text.sub(SIGN_IN) { |line| "#{Regexp.last_match(1)}#{TwoFactorTemplates::ASK}\n#{line}" }]
    end

    def plan_server(command)
      text = read("server.rb")
      cli = AuthenticationCommand::CLI_DEFAULT
      refuse "server.rb has no cli.default line (as road new writes it) to add turn-off-two-factor before" unless text.match?(cli)
      refuse "server.rb already has a turn-off-two-factor command: remove or rename it" if text.include?(COMMAND_NAME)

      @replaces << ["server.rb", text, text.sub(cli) { "#{command}#{Regexp.last_match(0)}" }]
      add_gems(GEMS)
    end

    def edit_app(app)
      app.add_top_requires(TOP_REQUIRES)
      app.add_class_requires(["two_factor", "routes/two_factor", "routes/sign_in_code"])
      MOUNTS.each { |path, routes| app.add_mount(path, routes) }
      app.text
    end

    def next_steps
      steps = "bundle install && road db migrate && road test. Native builds now need #{gem_flags(GEMS)}"
      File.exist?(File.join("views", ACCOUNT_VIEW)) ? steps : "#{steps}. Link to /two-factor from your account page"
    end
  end
end
