# The files `road generate password-reset` writes. CRuby only, never required by an app.
require_relative "authentication_templates"

class Road
  class PasswordResetTemplates
    SERVE = <<~RUBY.gsub(/^/, "  ")
      $stderr.puts Mailer.status
      server = Road::Server.from_env(%s.handler)
      server.every(1) { Jobs.work }
      server.run
    RUBY
    SIGN_IN_LINK = %(<p><a href="/password-reset">Forgot your password?</a></p>\n)

    def initialize(app) = @app = app

    def migration(plan)
      plan.source([
                    "# A row for each link that was sent and still works.",
                    "schema.create_table(:password_resets) do |t|",
                    "  t.string :token_digest, null: false",
                    "  t.integer :account_id, null: false",
                    "  t.integer :password_version, null: false",
                    "  t.integer :expires_at, null: false",
                    "end",
                    "schema.add_index :password_resets, :token_digest, unique: true"
                  ])
    end

    # Path => text, all but the migration and the views.
    def files
      {
        "jobs.rb" => jobs, "mailer.rb" => mailer, "password_reset.rb" => password_reset,
        "routes/password_reset.rb" => routes, "test/password_reset_test.rb" => test
      }
    end

    def jobs
      <<~RUBY
        # The app's background jobs, which wait in its database. server.rb calls Jobs.work every second.
        module Jobs
          # Every kind of job the app queues. A job of a kind that is missing here fails.
          def self.registry
            SpinJobs::Registry.new.register(PasswordReset::HANDLER, PasswordReset::Email.new)
          end

          # Runs up to ten waiting jobs. A failed one is tried again later, five times in all.
          def self.work
            ran = SpinJobs::Worker.new(queue, registry, poll_ms: 0).drain(10)
            queue.prune_done(3_600_000) if ran > 0
            ran
          end

          @queue = nil

          def self.queue
            @queue ||= begin
              SpinJobs.install(#{@app.app_module}.db)
              SpinJobs::Queue.new(#{@app.app_module}.db)
            end
          end
        end
      RUBY
    end

    def mailer
      <<~RUBY
        # Sends the app's email. With SMTP_HOST set, it goes through that mail server: set MAIL_FROM and
        # BASE_URL too, and usually SMTP_USER and SMTP_PASSWORD. Without it, each message becomes a file in
        # tmp/mail, which mail apps open.
        module Mailer
          # Links in emails start with it, never with the request's Host header, which a visitor can choose.
          BASE_URL = ENV.fetch("BASE_URL", "http://127.0.0.1:4592").delete_suffix("/")
          FROM = ENV.fetch("MAIL_FROM", "app@localhost")

          # Tests keep the messages in a SpinMail::TestDelivery here.
          def self.outbox=(delivery)
            @outbox = delivery
          end
          @outbox = nil

          # Where email goes, for the log. Raises when the settings are incomplete.
          def self.status
            host = ENV.fetch("SMTP_HOST", "")
            return "email: written to tmp/mail, not sent (set SMTP_HOST to send it)" if host.empty?

            missing = %w[MAIL_FROM BASE_URL].select { |name| ENV.fetch(name, "").empty? }
            raise ArgumentError, "email needs \#{missing.join(" and ")} beside SMTP_HOST" unless missing.empty?

            "email: sent through \#{host}"
          end

          def self.deliver(to, subject, text)
            message = SpinMail::Message.new(from: FROM, to: to, subject: subject, text: text)
            return @outbox.deliver(message) unless @outbox.nil?

            status
            host = ENV.fetch("SMTP_HOST", "")
            if host.empty?
              SpinMail::FileDelivery.new("tmp/mail").deliver(message)
            else
              # SMTP_SECURITY: starttls (port 587), tls (port 465), or none for a local server without TLS.
              SpinMail::SMTP.new(host: host, port: ENV.fetch("SMTP_PORT", "587").to_i, user: ENV.fetch("SMTP_USER", ""),
                password: ENV.fetch("SMTP_PASSWORD", ""), security: ENV.fetch("SMTP_SECURITY", "starttls").to_sym).deliver(message)
            end
          end
        end
      RUBY
    end

    def password_reset
      <<~RUBY
        # Choosing a new password through a link sent by email, for routes/password_reset.rb.
        #
        # The database keeps only a digest of each link. A link works once, for 15 minutes, and ends when
        # the password changes in any way.
        module PasswordReset
          MINUTES = 15
          HANDLER = "password_reset"

          # Asks for an email. An address without an account queues a job too, which sends nothing, so
          # neither the answer nor its time tells who has one.
          def self.ask(email)
            account = Account.where(email: email.strip).first
            Jobs.queue.enqueue("\#{HANDLER}-\#{SecureRandom.hex(16)}", HANDLER, account.nil? ? "0" : account.id.to_s)
          end

          # The account a link belongs to, or nil when the link is no use.
          def self.account(token)
            row = links.where(token_digest: digest(token)).first
            return nil if row.nil? || row["expires_at"].to_i <= Time.now.to_i

            found = Account[row["account_id"].to_i]
            found && found.password_version == row["password_version"].to_i ? found : nil
          end

          # Changes the password and signs the account out everywhere. False when the link is no use.
          def self.finish(token, password)
            found = account(token)
            return false if found.nil? || !Authentication.change_password(found, password)

            links.where(account_id: found.id).delete
            true
          end

          # Sends the email of one request.
          class Email
            def perform(job)
              account = Account[job.payload.to_i]
              return if account.nil?

              token = PasswordReset.create_link(account)
              Mailer.deliver(account.email, "Choose a new password", <<~TEXT)
                Someone, probably you, asked for a new password for \#{account.email}.

                Choose it here within \#{MINUTES} minutes:
                \#{Mailer::BASE_URL}/password-reset/\#{token}

                If it wasn't you, ignore this email. Your password stays as it is.
              TEXT
            rescue SpinMail::PermanentError => e
              raise SpinJobs::Permanent, e.message
            end
          end

          # Stores a link's digest and returns its token.
          def self.create_link(account)
            now = Time.now.to_i
            links.where(Spinoff[:expires_at] <= now).delete
            token = SecureRandom.urlsafe_base64(32)
            links.insert(token_digest: digest(token), account_id: account.id, password_version: account.password_version, expires_at: now + (MINUTES * 60))
            token
          end

          def self.links = #{@app.app_module}.db[:password_resets]
          def self.digest(token) = OpenSSL::Digest::SHA256.hexdigest(token)
        end
      RUBY
    end

    def routes
      <<~RUBY
        # Forgotten passwords, mounted at /password-reset.
        class PasswordResetRoutes < Road
          same_origin_writes
          csrf_protection
          # The address of a page with a link in it stays out of other sites' logs.
          before { set_header "referrer-policy", "no-referrer" }

          def self.new_password_page(token, errors)
            f = form_for(values: {}, errors: errors)
            html Views.layout(title: "Choose a new password") { Views.password_reset_edit(form: f, token: token) }
          end

          def self.ask_page(message)
            f = form_for(values: {}, errors: {})
            html Views.layout(title: "Forgot your password?") { Views.password_reset_new(form: f, message: message) }
          end

          get("") { ask_page("") }

          post "" do
            email = params["email"].to_s.scrub
            rate_limit "password_reset", to: 10, within: 180
            rate_limit "password_reset_address", to: 3, within: 900, by: email.strip.downcase
            PasswordReset.ask(email)
            ask_page("If that address has an account, a link is on its way to it.")
          end

          get "/:token" do |token|
            if PasswordReset.account(token).nil?
              status 404
              ask_page("That link has expired or was used. Ask for a new one.")
            else
              new_password_page(token, {})
            end
          end

          post "/:token" do |token|
            rate_limit "password_reset_choose", to: 10, within: 180
            password = params["password"].to_s
            problem = Authentication.password_problem(password)
            if !problem.empty? && !PasswordReset.account(token).nil?
              status 422
              new_password_page(token, { "password" => problem })
            elsif problem.empty? && PasswordReset.finish(token, password)
              redirect "/session/new", 303 # not signed in yet, so that signing in can ask for more than a password
            else
              status 404
              ask_page("That link has expired or was used. Ask for a new one.")
            end
          end
        end
      RUBY
    end

    def views
      {
        "password_reset/new.erb" => <<~ERB,
          <%# locals: (form:, message:) %>
          <h1>Forgot your password?</h1>
          <% unless message.empty? %><p role="status"><%= message %></p><% end %>
          <%== form.open("/password-reset") %>
            <%== form.field("email", "Email", type: "email", required: true, autocomplete: "username") %>
            <%== form.submit("Email me a link") %>
          <%== form.close %>
          <p><a href="/session/new">Sign in</a></p>
        ERB
        "password_reset/edit.erb" => <<~'ERB'
          <%# locals: (form:, token:) %>
          <h1>Choose a new password</h1>
          <%== form.open("/password-reset/#{token}") %>
            <%== form.field("password", "New password", type: "password", required: true, autocomplete: "new-password") %>
            <%== form.submit("Change password") %>
          <%== form.close %>
          <p>This signs you out everywhere.</p>
        ERB
      }
    end

    def test
      <<~RUBY
        # Forgotten passwords: runs on CRuby and as a native binary via bin/check.
        require_relative "../app"
        require "road/testing"

        APP = #{@app.app_class}
        $failures = 0

        def check(label, actual, expected)
          ok = actual == expected
          $failures += 1 unless ok
          puts "\#{ok ? "ok  " : "FAIL"} \#{label}: \#{actual}\#{ok ? "" : " (expected \#{expected})"}"
        end

        #{AuthenticationTemplates::BROWSER}
        path = ENV.fetch(#{@app.db_env.inspect}, "build/password_reset_test.sqlite3")
        Dir.mkdir("build") if path.start_with?("build/") && !Dir.exist?("build")
        [path, "\#{path}-wal", "\#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
        #{@app.app_module}.path = path
        #{@app.app_module}.migrate
        Road::Password.use(:pbkdf2, iterations: 1000) # quick digests, in this test only

        # The link in the newest email, after sending what waits.
        def link(outbox)
          Jobs.work
          text = outbox.messages.empty? ? "" : outbox.messages.last.body.unpack1("m")
          text[%r{/password-reset/[A-Za-z0-9_-]+}].to_s
        end

        outbox = SpinMail::TestDelivery.new
        Mailer.outbox = outbox
        password = "correct horse battery"
        Authentication.create("ada@example.com", password)

        phone = Browser.new
        phone.sign_in("ada@example.com", password)
        visitor = Browser.new
        asked = visitor.post("/password-reset", { "email" => "ADA@example.com " }, page: "/password-reset")
        unknown = visitor.post("/password-reset", { "email" => "bob@example.com" }, page: "/password-reset")
        plain = ->(response) { response.body.gsub(/value="[^"]*"/, "") }
        check "an unknown address gets the same answer", [unknown.status, plain.call(unknown) == plain.call(asked)], [200, true]
        first = link(outbox)
        check "one email, to the account", outbox.messages.map { |message| message.to.email }, ["ada@example.com"]
        token = first.split("/").last
        check "the database has no usable link", #{@app.app_module}.db[:password_resets].first.to_s.include?(token), false
        check "nor has the job", #{@app.app_module}.db[:spin_jobs].all.to_s.include?(token), false

        page = visitor.get(first)
        check "the link opens a form", [page.status, page.header("referrer-policy")], [200, "no-referrer"]
        check "a made-up link does not", visitor.get("/password-reset/made-up").status, 404
        check "a short password", visitor.post(first, { "password" => "short" }, page: first).status, 422
        forged = visitor.post(first, { "password" => "another long password" }, page: first, site: "cross-site")
        check "a form from another site", forged.status, 422
        changed = visitor.post(first, { "password" => "another long password" }, page: first)
        check "choose a new password", [changed.status, changed.header("location")], [303, "/session/new"]
        check "that does not sign in", visitor.get("/account").status, 303
        check "every device is signed out", phone.get("/account").status, 303
        check "the new password works", Authentication.check("ada@example.com", "another long password").nil?, false
        check "the old one does not", Authentication.check("ada@example.com", password).nil?, true
        check "a link works once", visitor.get(first).status, 404
        check "even in a page that was open", visitor.post(first, { "password" => "a third long password" }, page: "/password-reset").status, 404

        PasswordReset.ask("ada@example.com")
        second = link(outbox)
        #{@app.app_module}.db[:password_resets].update(expires_at: Time.now.to_i)
        check "an expired link", visitor.get(second).status, 404
        PasswordReset.ask("ada@example.com")
        third = link(outbox)
        check "a fresh link", visitor.get(third).status, 200
        Authentication.change_password(Account.first, "a fourth long password")
        check "ends when the password changes", visitor.get(third).status, 404

        PasswordResetRoutes.rate_limits
        statuses = Array.new(4) { Browser.new.post("/password-reset", { "email" => "cy@example.com" }, page: "/password-reset").status }
        check "an inbox cannot be flooded", statuses, [200, 200, 200, 429]

        puts $failures == 0 ? "all checks pass" : "\#{$failures} checks failed"
        exit($failures == 0 ? 0 : 1)
      RUBY
    end
  end
end
