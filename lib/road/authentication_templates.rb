# The files `road generate authentication` writes. CRuby only, never required by an app.
class Road
  class AuthenticationTemplates
    SESSION_LINES = [
      "  # Cookies go over HTTPS (and localhost) only. SECURE_COOKIES=0 allows plain HTTP in development.\n",
      "  server_sessions Authentication::SESSIONS, secure: ENV.fetch(\"SECURE_COOKIES\", \"1\") != \"0\"\n"
    ].freeze

    # For generated tests.
    BROWSER = <<~RUBY
      # A browser: keeps its cookies and sends the page's form token.
      class Browser
        attr_accessor :cookies

        def initialize
          @client = Road::Testing::Client.new(APP)
          @cookies = {}
        end

        def get(path) = keep(@client.get(path, headers: { "Cookie" => cookie }))

        def post(path, fields, page:, site: "same-origin", raw: "")
          token = get(page).body[/name="_csrf" value="([^"]+)"/, 1].to_s
          pairs = fields.merge("_csrf" => token).map { |k, v| "\#{Road.query_component(k)}=\#{Road.query_component(v)}" }
          headers = { "Content-Type" => "application/x-www-form-urlencoded", "Cookie" => cookie, "Sec-Fetch-Site" => site }
          keep(@client.request("POST", path, headers: headers, body: pairs.join("&") + raw))
        end

        def sign_in(email, password, to: "")
          post("/session", { "email" => email, "password" => password, "to" => to }, page: "/session/new")
        end

        private

        def cookie = @cookies.map { |name, value| "\#{name}=\#{value}" }.join("; ")

        def keep(response)
          response.header_values("set-cookie").each do |line|
            name, value = line.split(";", 2).first.split("=", 2)
            @cookies[name] = value
          end
          response
        end
      end
    RUBY

    # How the test of an app with accounts begins, up to its first check.
    def self.test_setup(app, name)
      <<~RUBY.chomp
        #{plain_test_setup(app, name)}
        Road::Password.use(:pbkdf2, iterations: 1000) # quick digests, in this test only
      RUBY
    end

    # The same without accounts, and so without passwords.
    def self.plain_test_setup(app, name)
      <<~RUBY.chomp
        require_relative "../app"
        require "road/testing"

        APP = #{app.app_class}
        $failures = 0

        def check(label, actual, expected)
          ok = actual == expected
          $failures += 1 unless ok
          puts "\#{ok ? "ok  " : "FAIL"} \#{label}: \#{actual}\#{ok ? "" : " (expected \#{expected})"}"
        end

        #{BROWSER}
        path = "build/#{name}_test.sqlite3" # never the app's own database, which this would delete
        Dir.mkdir("build") unless Dir.exist?("build")
        [path, "\#{path}-wal", "\#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
        #{app.app_module}.path = path
        #{app.app_module}.migrate
      RUBY
    end

    def initialize(app, sign_up:)
      @app = app
      @sign_up = sign_up
    end

    def migration(plan)
      plan.source([
                    "# An address counts once, whatever its letter case.",
                    "schema.create_table(:accounts) do |t|",
                    "  t.primary_key :id",
                    "  t.string :email, null: false, collate: \"NOCASE\"",
                    "  t.string :password_digest, null: false",
                    "  t.integer :password_version, null: false, default: 0",
                    "end",
                    "schema.add_index :accounts, :email, unique: true",
                    "schema.run Road::SQLiteSessions::SCHEMA"
                  ])
    end

    # Path => text, all but the migration and the views.
    def files
      written = {
        "models/account.rb" => model, "authentication.rb" => authentication,
        "routes/session.rb" => session_routes, "routes/account.rb" => account_routes
      }
      written["routes/sign_up.rb"] = sign_up_routes if @sign_up
      written.merge("test/authentication_test.rb" => test)
    end

    def model
      <<~RUBY
        # Account: who can sign in. The password itself is never stored, only its digest.
        class Account < Spinoff::Model
          def self.db = #{@app.app_module}.db

          table :accounts
          column :id, :integer
          column :email, :string, null: false
          column :password_digest, :string, null: false
          column :password_version, :integer, null: false, default: 0 # goes up with each change; ends older sessions

          def validate
            validates_format :email, with: /\\A[^@\\x00-\\x20\\x7f]+@[^@\\x00-\\x20\\x7f]+\\z/, message: "is not an address"
            validates_length :email, maximum: 254
            validates_uniqueness :email, case_sensitive: false
          end
        end
      RUBY
    end

    def authentication
      <<~RUBY
        # Accounts and sign-in, for the routes in routes/ and for your own.
        #
        #   before("/orders") { Authentication.require_sign_in }   # in #{@app.app_class}: closes /orders
        #   Authentication.account                                 # the signed-in Account, or nil
        #
        # A session is a row in this app's database: signing out deletes it, and changing the password
        # deletes every session of the account.
        module Authentication
          SESSIONS = Road::SQLiteSessions.new { #{@app.app_module}.path }
          MIN_PASSWORD = 12

          def self.account
            #{@app.app_class}.memo(:account) do
              id = #{@app.app_class}.session_account
              found = id.empty? ? nil : Account[id.to_i]
              found && #{@app.app_class}.session["password_version"] == found.password_version.to_s ? found : nil
            end
          end

          # Signs this browser in, with the account as it was when its password was checked: if the password
          # has changed since, the session is no use.
          def self.sign_in(account)
            #{@app.app_class}.login_session(account.id.to_s)
            #{@app.app_class}.session["password_version"] = account.password_version.to_s
          end

          # Sends a visitor who is not signed in to the sign-in page, and back here afterwards.
          def self.require_sign_in
            return unless account.nil?

            page = #{@app.app_class}.request_method == "GET" ? #{@app.app_class}.path : ""
            #{@app.app_class}.redirect "/session/new?to=\#{Road.query_component(page)}", 303
          end

          # Where to go after signing in: a page of this site only.
          def self.page_after(wanted) = #{@app.app_class}.local_path?(wanted) ? wanted : "/account"

          # The account with this address and password, or nil. An unknown address takes as long as a
          # wrong password, so the time does not tell who has an account.
          def self.check(email, password)
            return nil if password.empty? || password.bytesize > Road::Password::MAX_PASSWORD_BYTES

            found = Account.where(email: email.strip).first
            if found.nil?
              Road::Password.refuse(password)
              return nil
            end
            digest = found.password_digest
            return nil unless Road::Password.verify(password, digest)

            if Road::Password.needs_rehash?(digest)
              Account.where(id: found.id, password_digest: digest).update(password_digest: Road::Password.digest(password))
            end
            found
          end

          # What is wrong with a new password, or "".
          def self.password_problem(password)
            return "is too short (at least \#{MIN_PASSWORD} characters)" if password.length < MIN_PASSWORD
            return "is too long" if password.bytesize > Road::Password::MAX_PASSWORD_BYTES

            ""
          end

          # Creates an account. Returns the problems by field: none when it was created.
          def self.create(email, password)
            created = Account.new(email: email.strip, password_digest: "")
            errors = {}
            errors["email"] = created.errors.on(:email).first.to_s unless created.valid?
            problem = password_problem(password)
            errors["password"] = problem unless problem.empty?
            return errors unless errors.empty?

            created.password_digest = Road::Password.digest(password)
            created.save
            errors
          rescue Spinoff::UniqueConstraintViolation # someone took the address since the check above
            { "email" => "has already been taken" }
          end

          # Ends every session of the account; the caller signs this browser in again. False, with nothing
          # changed, when the password was changed since account was read.
          def self.change_password(account, password)
            version = account.password_version
            changed = Account.where(id: account.id, password_version: version)
              .update(password_digest: Road::Password.digest(password), password_version: version + 1)
            return false if changed == 0

            SESSIONS.session_revoke(account.id.to_s)
            true
          end

          # `create-account EMAIL`, with the password on standard input. Returns the exit status.
          def self.create_command(args)
            if args.length != 1
              $stderr.puts "usage: create-account EMAIL, with the password on standard input"
              return 2
            end
            #{@app.app_module}.migrate
            errors = create(args.first, read_password)
            errors.each { |field, problem| $stderr.puts "\#{field} \#{problem}" }
            puts "created \#{args.first}" if errors.empty?
            errors.empty? ? 0 : 1
          end

          # Typed at a terminal, the password stays off the screen.
          def self.read_password
            return $stdin.gets.to_s.chomp unless $stdin.tty?

            $stderr.print "Password: "
            system("stty", "-echo")
            begin
              $stdin.gets.to_s.chomp
            ensure
              system("stty", "echo")
              $stderr.puts
            end
          end
        end
      RUBY
    end

    def session_routes
      <<~RUBY
        # Signing in and out, mounted at /session.
        class SessionRoutes < Road
          same_origin_writes
          csrf_protection

          def self.sign_in_page(email, to, problem)
            f = form_for(values: { "email" => email, "to" => to }, errors: {})
            html Views.layout(title: "Sign in") { Views.authentication_sign_in(form: f, problem: problem) }
          end

          get "/new" do
            to = params["to"].to_s.scrub
            redirect Authentication.page_after(to), 303 unless Authentication.account.nil?
            sign_in_page("", to, "")
          end

          post "" do
            email = params["email"].to_s.scrub
            rate_limit "sign_in", to: 10, within: 180
            rate_limit "sign_in_address", to: 50, within: 180, by: email.strip.downcase
            found = Authentication.check(email, params["password"].to_s)
            if found.nil?
              status 401
              sign_in_page(email, params["to"].to_s.scrub, "Wrong address or password.")
            else
              Authentication.sign_in(found)
              redirect Authentication.page_after(params["to"].to_s.scrub), 303
            end
          end

          post "/delete" do
            logout_session
            redirect "/session/new", 303
          end
        end
      RUBY
    end

    def account_routes
      <<~RUBY
        # The signed-in account, mounted at /account: an example of protected pages.
        class AccountRoutes < Road
          same_origin_writes
          csrf_protection
          before { Authentication.require_sign_in }

          def self.password_page(errors)
            f = form_for(values: {}, errors: errors)
            html Views.layout(title: "Change password") { Views.authentication_password(form: f) }
          end

          get "" do
            tag = csrf_tag
            email = Authentication.account.email
            html Views.layout(title: "Account") { Views.authentication_account(email: email, csrf_tag: tag) }
          end

          get("/password") { password_page({}) }

          post "/password" do
            rate_limit "password", to: 10, within: 180
            account = Authentication.account
            password = params["password"].to_s
            errors = {}
            errors["current_password"] = "is wrong" if Authentication.check(account.email, params["current_password"].to_s).nil?
            problem = Authentication.password_problem(password)
            errors["password"] = problem unless problem.empty?
            if errors.empty? && !Authentication.change_password(account, password)
              errors["current_password"] = "has changed, try again"
            end
            if errors.empty?
              Authentication.sign_in(Account[account.id])
              redirect "/account", 303
            else
              status 422
              password_page(errors)
            end
          end
        end
      RUBY
    end

    def sign_up_routes
      <<~RUBY
        # Public sign-up, mounted at /sign-up. It tells when an address has an account already.
        class SignUpRoutes < Road
          same_origin_writes
          csrf_protection

          def self.sign_up_page(email, errors)
            f = form_for(values: { "email" => email }, errors: errors)
            html Views.layout(title: "Sign up") { Views.authentication_sign_up(form: f) }
          end

          get("") { sign_up_page("", {}) }

          post "" do
            rate_limit "sign_up", to: 10, within: 180
            email = params["email"].to_s.scrub
            errors = Authentication.create(email, params["password"].to_s)
            if errors.empty?
              Authentication.sign_in(Account.where(email: email.strip).first)
              redirect "/account", 303
            else
              status 422
              sign_up_page(email, errors)
            end
          end
        end
      RUBY
    end

    # Goes into server.rb.
    def command
      <<~RUBY
        cli.command("create-account", "Create an account: EMAIL, with the password on standard input") do |args|
          Authentication.create_command(args)
        end
      RUBY
    end

    def views
      pages = {
        "authentication/sign_in.erb" => <<~ERB,
          <%# locals: (form:, problem:) %>
          <h1>Sign in</h1>
          <% unless problem.empty? %><p role="alert"><%= problem %></p><% end %>
          <%== form.open("/session") %>
            <input type="hidden" name="to" value="<%= form.value("to") %>">
            <%== form.field("email", "Email", type: "email", required: true, autocomplete: "username") %>
            <%== form.field("password", "Password", type: "password", required: true, autocomplete: "current-password") %>
            <%== form.submit("Sign in") %>
          <%== form.close %>
          #{%(<p><a href="/sign-up">Sign up</a></p>\n) if @sign_up}
        ERB
        "authentication/account.erb" => <<~ERB,
          <%# locals: (email:, csrf_tag:) %>
          <h1>Account</h1>
          <p>Signed in as <%= email %>. <a href="/account/password">Change password</a></p>
          <form method="post" action="/session/delete">
            <%== csrf_tag %>
            <button type="submit">Sign out</button>
          </form>
        ERB
        "authentication/password.erb" => <<~ERB
          <%# locals: (form:) %>
          <h1>Change password</h1>
          <%== form.open("/account/password") %>
            <%== form.field("current_password", "Current password", type: "password", required: true, autocomplete: "current-password") %>
            <%== form.field("password", "New password", type: "password", required: true, autocomplete: "new-password") %>
            <%== form.submit("Change password") %>
          <%== form.close %>
          <p>This signs out your other devices. <a href="/account">Back</a></p>
        ERB
      }
      pages["authentication/sign_in.erb"] = "#{pages["authentication/sign_in.erb"].rstrip}\n"
      return pages unless @sign_up

      pages.merge("authentication/sign_up.erb" => <<~ERB)
        <%# locals: (form:) %>
        <h1>Sign up</h1>
        <%== form.open("/sign-up") %>
          <%== form.field("email", "Email", type: "email", required: true, autocomplete: "username") %>
          <%== form.field("password", "Password", type: "password", required: true, autocomplete: "new-password") %>
          <%== form.submit("Sign up") %>
        <%== form.close %>
        <p><a href="/session/new">Sign in</a></p>
      ERB
    end

    def test
      <<~RUBY
        # Accounts and sign-in: runs on CRuby and as a native binary via bin/check.
        #{AuthenticationTemplates.test_setup(@app, "authentication")}

        password = "correct horse battery"
        check "create an account", Authentication.create("ada@example.com", password), {}
        check "the same address in other letters", Authentication.create("ADA@example.com", password), { "email" => "has already been taken" }
        check "a bad address and a short password", Authentication.create("ada", "short").keys, %w[email password]
        check "the password is not stored", Account.first.password_digest.include?(password), false

        ada = Browser.new
        away = ada.get("/account/password")
        check "a visitor is sent to sign in", [away.status, away.header("location")], [303, "/session/new?to=%2Faccount%2Fpassword"]
        check "wrong password", ada.sign_in("ada@example.com", "wrong password").status, 401
        check "broken text", ada.post("/session", {}, page: "/session/new?to=%FF", raw: "&email=%FF%40x&to=%FF").status, 401
        check "unknown address", ada.sign_in("bob@example.com", password).status, 401
        ada.cookies["road.sid"] = "planted" # by someone who hopes it is still in use after signing in
        planted = ada.cookies.dup
        signed_in = ada.sign_in("Ada@Example.com", password, to: "/account/password")
        check "sign in, back to the page asked for", [signed_in.status, signed_in.header("location")], [303, "/account/password"]
        check "the cookie is new, HttpOnly and Secure", [ada.cookies["road.sid"] != planted["road.sid"],
                                                         signed_in.header("set-cookie").include?("HttpOnly"),
                                                         signed_in.header("set-cookie").include?("Secure")], [true, true, true]
        check "the account page", ada.get("/account").body.include?("ada@example.com"), true
        early = Browser.new
        early.cookies = planted
        check "a cookie from before signing in is no use", early.get("/account").status, 303

        elsewhere = Browser.new.sign_in("ada@example.com", password, to: "//evil.example")
        check "never on to another site", elsewhere.header("location"), "/account"
        forged = ada.post("/account/password", { "password" => "another long password" }, page: "/account/password", site: "cross-site")
        check "a form from another site", forged.status, 422
        bare = Road::Testing::Client.new(#{@app.app_class}).request("POST", "/session", body: "email=ada%40example.com",
          headers: { "Content-Type" => "application/x-www-form-urlencoded" })
        check "a form without its token", bare.status, 403

        phone = Browser.new
        phone.sign_in("ada@example.com", password)
        check "the phone is signed in", phone.get("/account").status, 200
        refused = ada.post("/account/password", { "current_password" => "nope", "password" => "another long password" }, page: "/account/password")
        check "changing the password needs the current one", refused.status, 422
        changed = ada.post("/account/password", { "current_password" => password, "password" => "another long password" }, page: "/account/password")
        check "change the password", changed.status, 303
        check "this browser stays signed in", ada.get("/account").status, 200
        check "the phone does not", phone.get("/account").status, 303
        late = Account.first
        late.password_version -= 1 # as a sign-in read it just before the change
        check "a password changed meanwhile is not overwritten", Authentication.change_password(late, "a third long password"), false
        # Such a sign-in may write its session after the change ended the others.
        Account.where(id: late.id).update(password_version: 9)
        check "nor does an old sign-in count", ada.get("/account").status, 303
        ada.sign_in("ada@example.com", "another long password")
        check "the old password is refused", Authentication.check("ada@example.com", password).nil?, true

        copied = Browser.new
        copied.cookies = ada.cookies.dup
        check "sign out", ada.post("/session/delete", {}, page: "/account").status, 303
        check "a copied cookie ends too", copied.get("/account").status, 303

        before = Account.first.password_digest
        Road::Password.use(:pbkdf2, iterations: 2000)
        Authentication.check("ada@example.com", "a wrong password")
        check "a wrong password leaves the digest", Account.first.password_digest == before, true
        check "signing in", Authentication.check("ada@example.com", "another long password").nil?, false
        check "strengthens an old digest", Road::Password.needs_rehash?(Account.first.password_digest), false
        #{sign_up_test}
        SessionRoutes.rate_limits
        statuses = Array.new(11) { Browser.new.sign_in("nobody@example.com", "wrong password").status }
        check "guessing is stopped", [statuses.first, statuses.last], [401, 429]

        puts $failures == 0 ? "all checks pass" : "\#{$failures} checks failed"
        exit($failures == 0 ? 0 : 1)
      RUBY
    end

    private

    def sign_up_test
      return "" unless @sign_up

      <<~RUBY

        eve = Browser.new
        taken = eve.post("/sign-up", { "email" => "ada@example.com", "password" => "a long password" }, page: "/sign-up")
        check "sign up with a taken address", taken.status, 422
        odd = eve.post("/sign-up", { "email" => "<script>", "password" => "short" }, page: "/sign-up")
        check "bad sign-up is explained and escaped", [odd.status, odd.body.include?("too short"), odd.body.include?("<script>")], [422, true, false]
        broken = eve.post("/sign-up", { "email" => "eve\\0@example.com", "password" => "a long password" }, page: "/sign-up")
        check "an address with a NUL", broken.status, 422
        joined = eve.post("/sign-up", { "email" => "eve@example.com", "password" => "a long password" }, page: "/sign-up")
        check "sign up", [joined.status, eve.get("/account").body.include?("eve@example.com")], [303, true]
      RUBY
    end
  end
end
