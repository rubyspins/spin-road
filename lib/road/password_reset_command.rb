# `road generate password-reset [--dry-run]`: lets people who forgot their password choose a
# new one through a link sent by email, in an app with `road generate authentication`.
# CRuby only, never required by an app.
require_relative "app_file"
require_relative "app_generator"
require_relative "migration_plan"
require_relative "password_reset_templates"

class Road
  class PasswordResetCommand < AppGenerator
    USAGE = "road generate password-reset [--dry-run]"
    FLAGS = %w[--dry-run].freeze
    PATH = "/password-reset"
    GEMS = { "spin-jobs" => "~> 0.4.1", "spin-mail" => "~> 0.1.1" }.freeze
    GEM_FLAGS = GEMS.keys.map { |name| "--gem #{name}" }.join(" ").freeze
    TOP_REQUIRES = ['require "openssl"', 'require "securerandom"', 'require "spin_jobs"', 'require "spin_mail"'].freeze
    SIGN_IN = "authentication/sign_in.erb"
    BUILD = /road-build (?:"\$test"|server\.rb)/

    def self.help
      <<~TEXT
        #{USAGE}
          In an app with accounts (road generate authentication): adds pages to ask for a link by
          email and to choose a new password with it, a mailer.rb for the app's email, a jobs.rb
          for its background jobs, and tests.
          A link works once, for 15 minutes. The server sends the email in the background, with
          the spin-jobs and spin-mail gems, which this adds to the Gemfile and bin/check. Until
          SMTP_HOST is set, email goes to files in tmp/mail. --dry-run lists every change and
          writes nothing.
      TEXT
    end

    private

    def plan(index_text)
      app_text = read("app.rb")
      app, problem = AppFile.read(app_text)
      refuse problem if problem
      check_app(app)
      migration, problem = MigrationPlan.make("create_password_resets", index_text)
      refuse problem if problem

      check_jobs
      templates = PasswordResetTemplates.new(app)
      @creates << [migration.path, templates.migration(migration)]
      @creates.concat(templates.files.to_a)
      plan_views(templates.views, sign_in_view)
      check_free
      @replaces << [INDEX, index_text, migration.index_text]
      plan_setup(app.app_class)
      @replaces << ["app.rb", app_text, edit_app(app)]
    end

    def check_app(app)
      unless app.requires?("authentication") && app.requires?("models/account")
        refuse "app.rb has no accounts: run road generate authentication first"
      end
      refuse "app.rb has password resets already (it requires password_reset)" if app.requires?("password_reset")
      refuse "app.rb already routes #{PATH}: move it, then run this again" if app.routes?(PATH)
    end

    # Two workers on one queue fail each other's jobs, so an app with a worker of its own is left alone.
    def check_jobs
      return unless File.file?("Gemfile") && read("Gemfile").match?(/^\s*gem ["']spin-jobs["']/)

      refuse "the app uses spin-jobs already, and its worker would fail the jobs that send these emails. " \
             "Generate password resets in a new app, and copy them from there"
    end

    def sign_in_view
      path = File.join("views", SIGN_IN)
      File.exist?(path) ? { SIGN_IN => "#{read(path).chomp}\n#{PasswordResetTemplates::SIGN_IN_LINK}" } : {}
    end

    def plan_setup(app_class)
      serve = "  Road::Server.from_env(#{app_class}.handler).run\n"
      server = read("server.rb")
      refuse "server.rb has no line `#{serve.strip}` (as road new writes it) to add sending email to" unless server.include?(serve)

      @replaces << ["server.rb", server, server.sub(serve) { format(PasswordResetTemplates::SERVE, app_class) }]
      change("Gemfile") do |text|
        GEMS.reduce(text) do |all, (name, version)|
          all.match?(/^\s*gem ["']#{name}["']/) ? all : "#{all.chomp}\ngem \"#{name}\", \"#{version}\"\n"
        end
      end
      change("bin/check") { |text| text.gsub(BUILD) { |build| "#{build} #{GEM_FLAGS}" } }
      change(".gitignore") { |text| text.match?(%r{^/?tmp/?$}) ? text : "#{text.chomp}\ntmp/\n" }
    end

    # Changes a file when there is one and it needs it.
    def change(path)
      return unless File.file?(path)

      text = read(path)
      changed = yield text
      @replaces << [path, text, changed] unless changed == text
    end

    def edit_app(app)
      app.add_top_requires(TOP_REQUIRES)
      app.add_class_requires(["jobs", "mailer", "password_reset", "routes/password_reset"])
      app.add_mount(PATH, "PasswordResetRoutes")
      app.text
    end

    def next_steps = "bundle install && road db migrate && road test. Native builds now need #{GEM_FLAGS}"
  end
end
