# The files `road generate two-factor` writes. CRuby only, never required by an app.
require_relative "authentication_templates"

class Road
  class TwoFactorTemplates
    ACCOUNT_LINK = %(<p><a href="/two-factor">Two-factor sign-in</a></p>\n)
    ASK = 'redirect TwoFactor.ask_for_code(found, params["to"].to_s.scrub), 303 if TwoFactor.on?(found)'

    def initialize(app) = @app = app

    def migration(plan)
      plan.source([
                    "# The secret an account shares with its authenticator app. It has to be readable to check codes, so",
                    "# whoever can read this table can make them.",
                    "schema.create_table(:two_factor_secrets) do |t|",
                    "  t.integer :account_id, null: false",
                    "  t.string :secret, null: false",
                    "  t.integer :last_step, null: false, default: 0 # the newest code used, so that none works twice",
                    "  t.integer :enabled_at # empty until the first code is right",
                    "end",
                    "schema.add_index :two_factor_secrets, :account_id, unique: true",
                    "",
                    "schema.create_table(:recovery_codes) do |t|",
                    "  t.integer :account_id, null: false",
                    "  t.string :code_digest, null: false",
                    "end",
                    "schema.add_index :recovery_codes, :account_id"
                  ])
    end

    # Path => text, all but the migration and the views.
    def files
      {
        "two_factor.rb" => two_factor, "routes/two_factor.rb" => routes, "routes/sign_in_code.rb" => code_routes,
        "test/two_factor_test.rb" => test
      }
    end

    def two_factor
      <<~RUBY
        # Codes from an authenticator app, asked for after the password: for routes/two_factor.rb, where people
        # turn them on, and routes/sign_in_code.rb, where they type them.
        #
        # Signing people in some other way of your own? Ask for a code there too, as routes/session.rb does.
        module TwoFactor
          ISSUER = #{@app.app_module.inspect} # the name authenticator apps show
          RECOVERY_CODES = 10
          MINUTES = 5 # from the password to the code

          def self.on?(account) = !secrets.where(account_id: account.id).exclude(enabled_at: nil).first.nil?

          # Makes a secret for the account to put in its app. Nothing changes for sign-ins until enable.
          def self.start(account)
            return if on?(account)

            #{@app.app_module}.db.transaction do
              secrets.where(account_id: account.id).delete
              secrets.insert(account_id: account.id, secret: SpinTotp.secret)
            end
          end

          # The secret of an account that has started but not finished, or "".
          def self.waiting_secret(account)
            row = secrets.where(account_id: account.id, enabled_at: nil).first
            row.nil? ? "" : row["secret"].to_s
          end

          # Turns codes on once the first one is right, and signs the account out everywhere: those sessions
          # needed a password only. The caller signs this browser in again. Returns recovery codes, or none
          # when the code is wrong.
          def self.enable(account, code)
            secret = waiting_secret(account)
            step = secret.empty? ? nil : SpinTotp.verify(secret, clean(code))
            return [] if step.nil?

            waiting = secrets.where(account_id: account.id, secret: secret, enabled_at: nil)
            return [] if waiting.update(enabled_at: Time.now.to_i, last_step: step) == 0

            Authentication::SESSIONS.session_revoke(account.id.to_s)
            new_recovery_codes(account)
          end

          def self.turn_off(account)
            #{@app.app_module}.db.transaction do
              secrets.where(account_id: account.id).delete
              recovery_codes.where(account_id: account.id).delete
            end
          end

          # Replaces the account's recovery codes. Only their digests are kept, so show these now.
          def self.new_recovery_codes(account)
            codes = Array.new(RECOVERY_CODES) { SpinTotp::Base32.encode(SecureRandom.random_bytes(10)) }
            #{@app.app_module}.db.transaction do
              recovery_codes.where(account_id: account.id).delete
              codes.each { |code| recovery_codes.insert(account_id: account.id, code_digest: digest(code)) }
            end
            codes.map { |code| code.scan(/.{4}/).join("-") }
          end

          def self.recovery_codes_left(account) = recovery_codes.where(account_id: account.id).count

          # Is this the account's code now, or one of its recovery codes? Either works once.
          def self.use(account, text)
            code = clean(text)
            row = secrets.where(account_id: account.id).exclude(enabled_at: nil).first
            return false if row.nil?

            step = SpinTotp.verify(row["secret"].to_s, code, after: row["last_step"].to_i)
            if step.nil?
              recovery_codes.where(account_id: account.id, code_digest: digest(code)).delete > 0
            else
              secrets.where(account_id: account.id).where(Spinoff[:last_step] < step).update(last_step: step) > 0
            end
          end

          # After the right password: remembers, for this browser and a few minutes, whose code to ask for.
          # Nobody is signed in yet. Returns the page to go to.
          def self.ask_for_code(account, wanted)
            #{@app.app_class}.logout_session # a new session, so that nobody who knows the old one can go on with it
            session = #{@app.app_class}.session
            session["code_for"] = account.id.to_s
            session["code_password_version"] = account.password_version.to_s
            session["code_until"] = (Time.now.to_i + (MINUTES * 60)).to_s
            "/sign-in-code?to=\#{Road.query_component(wanted)}"
          end

          # The account whose code this browser may type, or nil.
          def self.expected
            session = #{@app.app_class}.session
            return nil if session["code_until"].to_i <= Time.now.to_i

            account = Account[session["code_for"].to_i]
            account && account.password_version.to_s == session["code_password_version"] ? account : nil
          end

          def self.sign_in(account)
            %w[code_for code_password_version code_until].each { |key| #{@app.app_class}.session.delete(key) }
            Authentication.sign_in(account)
          end

          # `turn-off-two-factor EMAIL`, for someone who lost both the phone and the recovery codes. Make sure
          # that it is them. Returns the exit status.
          def self.turn_off_command(args)
            if args.length != 1
              $stderr.puts "usage: turn-off-two-factor EMAIL"
              return 2
            end
            account = Account.where(email: args.first).first
            if account.nil?
              $stderr.puts "no account \#{args.first}"
              return 1
            end
            turn_off(account)
            puts "\#{account.email} signs in with the password alone now"
            0
          end

          def self.secrets = #{@app.app_module}.db[:two_factor_secrets]
          def self.recovery_codes = #{@app.app_module}.db[:recovery_codes]
          def self.clean(text) = text.scrub("").delete(" -").upcase
          def self.digest(code) = OpenSSL::Digest::SHA256.hexdigest(code)
        end
      RUBY
    end

    def routes
      <<~RUBY
        # Turning codes on and off, mounted at /two-factor.
        class TwoFactorRoutes < Road
          same_origin_writes
          csrf_protection
          before { Authentication.require_sign_in }
          # These pages show secrets: no browser or proxy keeps a copy.
          before { set_header "cache-control", "no-store" }

          def self.settings_page(problem)
            account = Authentication.account
            left = TwoFactor.on?(account) ? TwoFactor.recovery_codes_left(account) : -1
            f = form_for(values: {}, errors: problem.empty? ? {} : { "password" => problem })
            html Views.layout(title: "Two-factor sign-in") { Views.two_factor_settings(form: f, left: left) }
          end

          def self.setup_page(secret, problem)
            uri = SpinTotp.uri(secret, account: Authentication.account.email, issuer: TwoFactor::ISSUER)
            f = form_for(values: {}, errors: problem.empty? ? {} : { "code" => problem })
            html Views.layout(title: "Set up two-factor sign-in") {
              Views.two_factor_setup(form: f, key: secret.scan(/.{1,4}/).join(" "), uri: uri)
            }
          end

          def self.codes_page(codes)
            html Views.layout(title: "Recovery codes") { Views.two_factor_codes(codes: codes) }
          end

          # The signed-in person knows the password too, not just someone at their open browser.
          def self.password_right?
            rate_limit "two_factor", to: 10, within: 180
            !Authentication.check(Authentication.account.email, params["password"].to_s).nil?
          end

          get("") { settings_page("") }

          post "" do
            account = Authentication.account
            if !password_right?
              status 422
              settings_page("is wrong")
            elsif TwoFactor.on?(account)
              redirect "/two-factor", 303
            else
              TwoFactor.start(account)
              setup_page(TwoFactor.waiting_secret(account), "")
            end
          end

          post "/confirm" do
            rate_limit "two_factor", to: 10, within: 180
            account = Authentication.account
            secret = TwoFactor.waiting_secret(account)
            redirect "/two-factor", 303 if secret.empty?

            codes = TwoFactor.enable(account, params["code"].to_s)
            if codes.empty?
              status 422
              setup_page(secret, "is wrong. Check that the time on your phone is right")
            else
              Authentication.sign_in(account)
              codes_page(codes)
            end
          end

          post "/recovery-codes" do
            account = Authentication.account
            if password_right? && TwoFactor.on?(account)
              codes_page(TwoFactor.new_recovery_codes(account))
            else
              status 422
              settings_page("is wrong")
            end
          end

          post "/off" do
            if password_right?
              TwoFactor.turn_off(Authentication.account)
              redirect "/two-factor", 303
            else
              status 422
              settings_page("is wrong")
            end
          end
        end
      RUBY
    end

    def code_routes
      <<~RUBY
        # The second step of signing in, mounted at /sign-in-code.
        class SignInCodeRoutes < Road
          same_origin_writes
          csrf_protection

          def self.code_page(to, problem)
            f = form_for(values: { "to" => to }, errors: problem.empty? ? {} : { "code" => problem })
            html Views.layout(title: "Enter your code") { Views.two_factor_sign_in(form: f) }
          end

          get "" do
            redirect "/session/new", 303 if TwoFactor.expected.nil?
            code_page(params["to"].to_s.scrub, "")
          end

          post "" do
            account = TwoFactor.expected
            redirect "/session/new", 303 if account.nil?

            # There are only a million codes, so guessing has to be slow.
            rate_limit "sign_in_code", to: 5, within: 300, by: account.id.to_s
            to = params["to"].to_s.scrub
            if TwoFactor.use(account, params["code"].to_s)
              TwoFactor.sign_in(account)
              redirect Authentication.page_after(to), 303
            else
              status 401
              code_page(to, "is wrong or was used")
            end
          end
        end
      RUBY
    end

    # Goes into server.rb.
    def command
      <<~RUBY
        cli.command("turn-off-two-factor", "Let someone who lost their phone sign in with the password alone: EMAIL") do |args|
          TwoFactor.turn_off_command(args)
        end
      RUBY
    end

    def views
      {
        "two_factor/settings.erb" => <<~ERB,
          <%# locals: (form:, left:) %>
          <h1>Two-factor sign-in</h1>
          <% if left < 0 %>
          <p>It is off. Turn it on to sign in with a code from an authenticator app on your phone as well as your password.</p>
          <%== form.open("/two-factor") %>
            <%== form.field("password", "Your password", type: "password", required: true, autocomplete: "current-password") %>
            <%== form.submit("Turn on") %>
          <%== form.close %>
          <% else %>
          <p>It is on. Recovery codes left: <%= left %>.</p>
          <%== form.open("/two-factor/recovery-codes") %>
            <%== form.field("password", "Your password", type: "password", required: true, autocomplete: "current-password") %>
            <%== form.submit("Make new recovery codes") %>
            <button type="submit" formaction="/two-factor/off">Turn off</button>
          <%== form.close %>
          <% end %>
          <p><a href="/account">Account</a></p>
        ERB
        "two_factor/setup.erb" => <<~ERB,
          <%# locals: (form:, key:, uri:) %>
          <h1>Set up two-factor sign-in</h1>
          <p>Add this key to your authenticator app: <code><%= key %></code></p>
          <p>On your phone already? <a href="<%= uri %>">Open the app</a></p>
          <%== form.open("/two-factor/confirm") %>
            <%== form.field("code", "The code it shows", required: true, autocomplete: "one-time-code", attrs: { "inputmode" => "numeric" }) %>
            <%== form.submit("Turn on") %>
          <%== form.close %>
        ERB
        "two_factor/codes.erb" => <<~ERB,
          <%# locals: (codes:) %>
          <h1>Recovery codes</h1>
          <p>Keep these somewhere safe. If you lose your phone, each one signs you in once. They are not shown again.</p>
          <ul>
          <% codes.each do |code| %>
            <li><code><%= code %></code></li>
          <% end %>
          </ul>
          <p><a href="/two-factor">Done</a></p>
        ERB
        "two_factor/sign_in.erb" => <<~ERB
          <%# locals: (form:) %>
          <h1>Enter your code</h1>
          <%== form.open("/sign-in-code") %>
            <input type="hidden" name="to" value="<%= form.value("to") %>">
            <%== form.field("code", "Code from your authenticator app, or a recovery code", required: true, autocomplete: "one-time-code") %>
            <%== form.submit("Sign in") %>
          <%== form.close %>
          <p><a href="/session/new">Start again</a></p>
        ERB
      }
    end

    def test
      <<~RUBY
        # Two-factor sign-in: runs on CRuby and as a native binary via bin/check.
        #{AuthenticationTemplates.test_setup(@app, "two_factor")}

        password = "correct horse battery"
        page = "/two-factor"
        Authentication.create("ada@example.com", password)
        Authentication.create("bob@example.com", password)
        ada = Account.where(email: "ada@example.com").first
        browser = Browser.new
        browser.sign_in("ada@example.com", password)
        phone = Browser.new
        phone.sign_in("ada@example.com", password)

        check "it is off at first", TwoFactor.on?(ada), false
        check "turning it on needs the password", browser.post(page, { "password" => "wrong password" }, page: page).status, 422
        shown = browser.post(page, { "password" => password }, page: page)
        secret = TwoFactor.waiting_secret(ada)
        check "the page shows the key", [shown.status, shown.body.include?(secret.scan(/.{1,4}/).join(" "))], [200, true]
        check "and is not kept anywhere", shown.header("cache-control"), "no-store"
        check "it is still off", [TwoFactor.on?(ada), Browser.new.sign_in("ada@example.com", password).header("location")], [false, "/account"]
        check "a wrong code", browser.post("/two-factor/confirm", { "code" => "nonsense" }, page: page).status, 422
        code = SpinTotp.code(secret)
        done = browser.post("/two-factor/confirm", { "code" => "\#{code[0, 3]} \#{code[3, 3]}" }, page: page)
        codes = done.body.scan(/<code>([A-Z2-7-]+)<\\/code>/).flatten
        check "the right one turns it on, with recovery codes", [done.status, codes.uniq.length, TwoFactor.on?(ada)], [200, 10, true]
        check "this browser stays signed in", browser.get("/account").status, 200
        check "other devices do not", phone.get("/account").status, 303
        check "the database has no usable recovery code", TwoFactor.recovery_codes.all.to_s.include?(codes.first.delete("-")), false

        check "there is no code to type before a password", Browser.new.get("/sign-in-code").status, 303
        first = phone.sign_in("ada@example.com", password, to: "/account/password")
        check "the password is not enough", [first.header("location"), phone.get("/account").status], ["/sign-in-code?to=%2Faccount%2Fpassword", 303]
        old = phone.cookies.dup
        form = "/sign-in-code?to=%2Faccount%2Fpassword"
        used = phone.post("/sign-in-code", { "code" => code }, page: form)
        check "a code works once", [used.status, phone.get("/account").status], [401, 303]
        TwoFactor.secrets.update(last_step: 0) # as if some time had passed
        second = phone.post("/sign-in-code", { "code" => SpinTotp.code(secret), "to" => "/account/password" }, page: form)
        check "sign in, back to the page asked for", [second.header("location"), phone.get("/account").status], ["/account/password", 200]
        stale = Browser.new
        stale.cookies = old
        check "the cookie from before the code is no use", [stale.get("/account").status, stale.get("/sign-in-code").status], [303, 303]

        planted = Browser.new
        planted.sign_in("bob@example.com", password)
        copied = planted.cookies.dup # by someone who hopes it is still in use after the password
        planted.sign_in("ada@example.com", password)
        thief = Browser.new
        thief.cookies = copied
        check "nor is one from before the password", thief.get("/sign-in-code").status, 303

        SignInCodeRoutes.rate_limits
        lost = Browser.new
        lost.sign_in("ada@example.com", password)
        recovered = lost.post("/sign-in-code", { "code" => codes.first.downcase }, page: "/sign-in-code")
        check "a recovery code signs in", [recovered.status, lost.get("/account").status], [303, 200]
        again = Browser.new
        again.sign_in("ada@example.com", password)
        check "once", again.post("/sign-in-code", { "code" => codes.first }, page: "/sign-in-code").status, 401
        check "nine are left", lost.get(page).body.include?("Recovery codes left: 9"), true
        bob = Browser.new
        bob.sign_in("bob@example.com", password)
        check "other accounts are not asked", bob.get("/account").status, 200
        check "and one account's codes do not work for another", TwoFactor.use(Account.where(email: "bob@example.com").first, codes.last), false

        halfway = Browser.new
        halfway.sign_in("ada@example.com", password)
        Authentication.change_password(ada, "another long password")
        check "a changed password ends a sign-in halfway", halfway.get("/sign-in-code").status, 303
        reset = Browser.new.sign_in("ada@example.com", "another long password")
        check "and the new one still needs a code", reset.header("location"), "/sign-in-code?to="

        SessionRoutes.rate_limits
        guesser = Browser.new
        guesser.sign_in("ada@example.com", "another long password")
        statuses = Array.new(6) { guesser.post("/sign-in-code", { "code" => "nonsense" }, page: "/sign-in-code").status }
        check "guessing is stopped", statuses.last, 429

        lost.sign_in("ada@example.com", "another long password")
        check "the command for a lost phone", TwoFactor.turn_off_command(["ADA@example.com"]), 0
        check "leaves the password alone", Browser.new.sign_in("ada@example.com", "another long password").header("location"), "/account"
        check "and no recovery codes", TwoFactor.recovery_codes_left(ada), 0

        puts $failures == 0 ? "all checks pass" : "\#{$failures} checks failed"
        exit($failures == 0 ? 0 : 1)
      RUBY
    end
  end
end
