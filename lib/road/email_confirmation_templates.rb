# The files `road generate email-confirmation` writes. CRuby only, never required by an app.
require_relative "authentication_templates"

class Road
  class EmailConfirmationTemplates
    ACCOUNT_LINK = %(<p><a href="/email-confirmation">Confirm your email address</a></p>\n)
    REGISTER = ".register(EmailConfirmation::HANDLER, EmailConfirmation::Email.new)"

    def initialize(app) = @app = app

    def migration(plan)
      plan.source([
                    "# A row for each link that was sent and still works.",
                    "schema.create_table(:email_confirmations) do |t|",
                    "  t.string :token_digest, null: false",
                    "  t.integer :account_id, null: false",
                    "  t.string :email, null: false",
                    "  t.integer :expires_at, null: false",
                    "end",
                    "schema.add_index :email_confirmations, :token_digest, unique: true",
                    "",
                    "# The address each account has confirmed. It counts while the account still has that address.",
                    "schema.create_table(:confirmed_emails) do |t|",
                    "  t.integer :account_id, null: false",
                    "  t.string :email, null: false",
                    "end",
                    "schema.add_index :confirmed_emails, :account_id, unique: true"
                  ])
    end

    # Path => text, all but the migration and the views.
    def files
      {
        "email_confirmation.rb" => email_confirmation, "routes/email_confirmation.rb" => routes,
        "test/email_confirmation_test.rb" => test
      }
    end

    def email_confirmation
      <<~RUBY
        # Checking that people own the address of their account, for routes/email_confirmation.rb.
        #
        #   before("/orders") { EmailConfirmation.require_confirmed }   # in #{@app.app_class}: closes /orders
        #   EmailConfirmation.confirmed?(account)
        #
        # A link belongs to one account and one address. An account whose address changes has to confirm the
        # new one.
        module EmailConfirmation
          HOURS = 24
          HANDLER = "email_confirmation"

          # Asks for an email with a link, after sign-up and after an address changes.
          def self.ask(account)
            Jobs.queue.enqueue("\#{HANDLER}-\#{SecureRandom.hex(16)}", HANDLER, account.id.to_s)
          end

          def self.confirmed?(account) = !confirmed.where(account_id: account.id, email: account.email).first.nil?

          # Sends people who are not signed in to the sign-in page, and those who have not confirmed their
          # address to the page that asks for a link.
          def self.require_confirmed
            Authentication.require_sign_in
            #{@app.app_class}.redirect "/email-confirmation", 303 unless confirmed?(Authentication.account)
          end

          # Is this a link for the account, at the address it has now?
          def self.valid?(token, account)
            row = links.where(token_digest: digest(token), account_id: account.id, email: account.email).first
            !row.nil? && row["expires_at"].to_i > Time.now.to_i
          end

          # Confirms the account's address. False when the link is no use.
          def self.finish(token, account)
            return false unless valid?(token, account)

            #{@app.app_module}.db.transaction do
              links.where(account_id: account.id).delete
              confirmed.where(account_id: account.id).delete
              confirmed.insert(account_id: account.id, email: account.email)
            end
            true
          end

          # Sends the email of one request.
          class Email
            def perform(job)
              account = Account[job.payload.to_i]
              return if account.nil? || EmailConfirmation.confirmed?(account)

              token = EmailConfirmation.create_link(account)
              Mailer.deliver(account.email, "Confirm your email address", <<~TEXT)
                Confirm that \#{account.email} is the address of your account. This works for \#{HOURS} hours:
                \#{Mailer::BASE_URL}/email-confirmation/\#{token}

                If you have no account with us, ignore this email.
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
            links.insert(token_digest: digest(token), account_id: account.id, email: account.email, expires_at: now + (HOURS * 3600))
            token
          end

          def self.links = #{@app.app_module}.db[:email_confirmations]
          def self.confirmed = #{@app.app_module}.db[:confirmed_emails]
          def self.digest(token) = OpenSSL::Digest::SHA256.hexdigest(token)
        end
      RUBY
    end

    def routes
      <<~RUBY
        # Confirming an email address, mounted at /email-confirmation. It needs a sign-in: with the link alone,
        # someone could sign up with your address and have you confirm it for them.
        class EmailConfirmationRoutes < Road
          same_origin_writes
          csrf_protection
          before { Authentication.require_sign_in }
          # The address of a page with a link in it stays out of other sites' logs.
          before { set_header "referrer-policy", "no-referrer" }

          def self.ask_page(message)
            tag = csrf_tag
            account = Authentication.account
            done = EmailConfirmation.confirmed?(account)
            html Views.layout(title: "Your email address") {
              Views.email_confirmation_new(email: account.email, confirmed: done, message: message, csrf_tag: tag)
            }
          end

          get("") { ask_page("") }

          post "" do
            account = Authentication.account
            rate_limit "email_confirmation", to: 3, within: 900, by: account.id.to_s
            EmailConfirmation.ask(account)
            ask_page("A link is on its way to you.")
          end

          # Only shows a button: mail scanners open links by themselves.
          get "/:token" do |token|
            account = Authentication.account
            if EmailConfirmation.valid?(token, account)
              tag = csrf_tag
              html Views.layout(title: "Confirm your email address") {
                Views.email_confirmation_edit(email: account.email, token: token, csrf_tag: tag)
              }
            else
              status 404
              ask_page("That link has expired, was used, or is for another account.")
            end
          end

          post "/:token" do |token|
            if EmailConfirmation.finish(token, Authentication.account)
              redirect "/email-confirmation", 303
            else
              status 404
              ask_page("That link has expired, was used, or is for another account.")
            end
          end
        end
      RUBY
    end

    def views
      {
        "email_confirmation/new.erb" => <<~ERB,
          <%# locals: (email:, confirmed:, message:, csrf_tag:) %>
          <h1>Your email address</h1>
          <% unless message.empty? %><p role="status"><%= message %></p><% end %>
          <% if confirmed %>
          <p><%= email %> is confirmed. <a href="/account">Account</a></p>
          <% else %>
          <p><%= email %> is not confirmed yet. Open the link we sent there, or ask for a new one.</p>
          <form method="post" action="/email-confirmation">
            <%== csrf_tag %>
            <button type="submit">Email me a link</button>
          </form>
          <% end %>
        ERB
        "email_confirmation/edit.erb" => <<~ERB
          <%# locals: (email:, token:, csrf_tag:) %>
          <h1>Confirm your email address</h1>
          <form method="post" action="/email-confirmation/<%= token %>">
            <%== csrf_tag %>
            <button type="submit">Confirm <%= email %></button>
          </form>
        ERB
      }
    end

    def test
      <<~RUBY
        # Confirming an email address: runs on CRuby and as a native binary via bin/check.
        #{AuthenticationTemplates.test_setup(@app, "email_confirmation")}

        # The link in the newest email, after sending what waits.
        def link(outbox)
          Jobs.work
          text = outbox.messages.empty? ? "" : outbox.messages.last.body.unpack1("m")
          text[%r{/email-confirmation/[A-Za-z0-9_-]+}].to_s
        end

        def confirmed?(id) = EmailConfirmation.confirmed?(Account[id])

        outbox = SpinMail::TestDelivery.new
        Mailer.outbox = outbox
        password = "correct horse battery"
        page = "/email-confirmation"
        Authentication.create("ada@example.com", password)
        Authentication.create("bob@example.com", password)
        ada_id = Account.where(email: "ada@example.com").first.id
        ada = Browser.new
        ada.sign_in("ada@example.com", password)
        bob = Browser.new
        bob.sign_in("bob@example.com", password)

        check "a new account is not confirmed", confirmed?(ada_id), false
        check "ask for a link", ada.post(page, {}, page: page).status, 200
        first = link(outbox)
        check "one email, to the account", outbox.messages.map { |message| message.to.email }, ["ada@example.com"]
        token = first.split("/").last
        check "the database has no usable link", EmailConfirmation.links.first.to_s.include?(token), false
        away = Browser.new.get(first)
        check "a visitor signs in first", [away.status, away.header("location").start_with?("/session/new?to=")], [303, true]
        check "the link is no use to another account", [bob.get(first).status, bob.post(first, {}, page: page).status], [404, 404]
        opened = ada.get(first)
        check "opening it changes nothing", [opened.status, opened.header("referrer-policy"), confirmed?(ada_id)], [200, "no-referrer", false]
        forged = ada.post(first, {}, page: first, site: "cross-site")
        check "a form from another site", [forged.status, confirmed?(ada_id)], [422, false]
        check "confirm", [ada.post(first, {}, page: first).status, confirmed?(ada_id)], [303, true]
        check "the page says so", ada.get(page).body.include?("ada@example.com is confirmed"), true
        check "a link works once", ada.post(first, {}, page: "/account").status, 404

        Account.where(id: ada_id).update(email: "ada@example.org")
        check "a new address is not confirmed", confirmed?(ada_id), false
        EmailConfirmation.ask(Account[ada_id])
        second = link(outbox)
        check "its link goes there", outbox.messages.last.to.email, "ada@example.org"
        Account.where(id: ada_id).update(email: "ada@example.net")
        check "a link for an older address", [ada.post(second, {}, page: page).status, confirmed?(ada_id)], [404, false]
        EmailConfirmation.ask(Account[ada_id])
        third = link(outbox)
        EmailConfirmation.links.update(expires_at: Time.now.to_i)
        check "an expired link", ada.get(third).status, 404

        EmailConfirmationRoutes.rate_limits
        statuses = Array.new(4) { bob.post(page, {}, page: page).status }
        check "an inbox cannot be flooded", statuses, [200, 200, 200, 429]

        puts $failures == 0 ? "all checks pass" : "\#{$failures} checks failed"
        exit($failures == 0 ? 0 : 1)
      RUBY
    end
  end
end
