# `road generate email-confirmation [--dry-run]`: checks that people own the address of their
# account through a link sent by email, in an app with `road generate password-reset`.
# CRuby only, never required by an app.
require_relative "app_file"
require_relative "app_generator"
require_relative "email_confirmation_templates"
require_relative "migration_plan"

class Road
  class EmailConfirmationCommand < AppGenerator
    USAGE = "road generate email-confirmation [--dry-run]"
    FLAGS = %w[--dry-run].freeze
    PATH = "/email-confirmation"
    ACCOUNT_VIEW = "authentication/account.erb"
    SIGN_UP = "routes/sign_up.rb"
    SIGNED_UP = /^( *)Authentication\.sign_in\(Account\.where\(email: email\.strip\)\.first\)$/
    REGISTRY = /^( *)SpinJobs::Registry\.new\b.*$(?:\n *\..*$)*/

    def self.help
      <<~TEXT
        #{USAGE}
          In an app that sends email (road generate password-reset): sends a link after sign-up, and
          adds a page that asks for another and confirms the address, with tests. A link works for
          24 hours, for the account and the address it was sent to. Nothing is closed to people who
          have not confirmed: call EmailConfirmation.require_confirmed where you want that.
          --dry-run lists every change and writes nothing.
      TEXT
    end

    private

    def plan(index_text)
      app_text = read("app.rb")
      app, problem = AppFile.read(app_text)
      refuse problem if problem
      check_app(app)
      migration, problem = MigrationPlan.make("create_email_confirmations", index_text)
      refuse problem if problem

      templates = EmailConfirmationTemplates.new(app)
      @creates << [migration.path, templates.migration(migration)]
      @creates.concat(templates.files.to_a)
      plan_views(templates.views, account_view)
      check_free
      @replaces << [INDEX, index_text, migration.index_text]
      plan_jobs
      plan_sign_up
      @replaces << ["app.rb", app_text, edit_app(app)]
    end

    def check_app(app)
      refuse "app.rb has email confirmation already (it requires email_confirmation)" if app.requires?("email_confirmation")
      unless app.requires?("authentication") && app.requires?("mailer") && app.requires?("jobs")
        refuse "the app sends no email yet: run road generate password-reset first"
      end
      refuse "app.rb already routes #{PATH}: move it, then run this again" if app.routes?(PATH)
    end

    def account_view
      path = File.join("views", ACCOUNT_VIEW)
      File.exist?(path) ? { ACCOUNT_VIEW => "#{read(path).chomp}\n#{EmailConfirmationTemplates::ACCOUNT_LINK}" } : {}
    end

    def plan_jobs
      jobs = read("jobs.rb")
      refuse "jobs.rb has no line that starts with SpinJobs::Registry.new to add the new job to" unless jobs.match?(REGISTRY)

      @replaces << ["jobs.rb", jobs, jobs.sub(REGISTRY) { |all| "#{all}\n#{Regexp.last_match(1)}  #{EmailConfirmationTemplates::REGISTER}" }]
    end

    # An app without the generated sign-up page sends the first email itself.
    def plan_sign_up
      text = File.file?(SIGN_UP) ? read(SIGN_UP) : ""
      @asks = text.match?(SIGNED_UP)
      @replaces << [SIGN_UP, text, text.sub(SIGNED_UP) { sign_up_lines(Regexp.last_match(1)) }] if @asks
    end

    def sign_up_lines(indent)
      ["account = Account.where(email: email.strip).first", "Authentication.sign_in(account)", "EmailConfirmation.ask(account)"]
        .map { |line| indent + line }.join("\n")
    end

    def edit_app(app)
      app.add_class_requires(["email_confirmation", "routes/email_confirmation"])
      app.add_mount(PATH, "EmailConfirmationRoutes")
      app.text
    end

    def next_steps
      steps = [super]
      steps << "Call EmailConfirmation.ask(account) where you create accounts" unless @asks
      steps << "Link to #{PATH} from your account page" unless File.exist?(File.join("views", ACCOUNT_VIEW))
      steps.join(". ")
    end
  end
end
