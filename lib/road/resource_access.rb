# Who may use a generated resource: `road generate resource ... --access public|signed-in|owner`.
# Changes the public templates of Road::ResourceTemplates, and writes the test of a closed
# resource. CRuby only, never required by an app.
require_relative "authentication_templates"

class Road
  class ResourceAccess
    KINDS = %w[public signed-in owner].freeze
    OPEN = "# Add app authorization (for example a `before` filter) before exposing write routes publicly.\n"

    OWN = "# People see and change their own records only. Others answer 404, as if they did not exist.\n"
    SHARED = "# For people who are signed in. All of them see and change every record.\n"

    attr_reader :model, :plural, :html

    # kind is nil when nobody chose: public.
    def initialize(kind, model_class, plural, html:)
      @kind = kind || "public"
      @chosen = !kind.nil?
      @model = model_class
      @plural = plural
      @html = html
    end

    def public? = @kind == "public"
    def owner? = @kind == "owner"

    # Why this app cannot have it, or nil.
    def problem(app, fields)
      return if public?
      unless app.requires?("authentication") && app.requires?("models/account")
        return "--access #{@kind} needs accounts: run road generate authentication first, then this again"
      end

      return unless owner? && fields.any? { |f| f.name == "account_id" }

      "account_id is the owner's column with --access owner: choose another name for the field"
    end

    def migration_lines = owner? ? ["  t.integer :account_id, null: false"] : []
    def index_lines = owner? ? ["schema.add_index :#{@plural}, :account_id"] : []

    def owned_model(text)
      return text unless owner?

      id = "  column :id, :integer\n"
      swap(text, id, "#{id}  column :account_id, :integer, null: false # the owner, never taken from a request\n")
    end

    def routes(text)
      return text if public?

      text = guard(swap(text, OPEN, owner? ? OWN : SHARED))
      owner? ? own(text) : text
    end

    def test(app, fields)
      <<~RUBY
        # Who may use /#{@plural}: runs on CRuby and as a native binary via bin/check.
        #{AuthenticationTemplates.test_setup(app, @plural)}

        password = "correct horse battery"
        people = ["ada@example.com", "bob@example.com"].map do |email|
          Authentication.create(email, password)
          browser = Browser.new
          browser.sign_in(email, password)
          browser
        end
        ada = people[0]
        bob = people[1]
        visitor = Browser.new

        #{@html ? html_checks(fields) : json_checks(fields)}
        puts $failures == 0 ? "all checks pass" : "\#{$failures} checks failed"
        exit($failures == 0 ? 0 : 1)
      RUBY
    end

    # Said after writing public routes into an app with accounts, when nobody asked for public ones.
    def note(app)
      return if @chosen || !app.requires?("authentication")

      "note: /#{@plural} is open to everyone. --access owner or --access signed-in closes it"
    end

    private

    # A template that has changed must not leave a resource open without anyone noticing.
    def swap(text, from, to)
      raise ArgumentError, "the resource template has no #{from.inspect}" unless text.include?(from)

      text.gsub(from) { to }
    end

    def guard(text)
      return swap(text, "  csrf_protection\n", "  csrf_protection\n  before { Authentication.require_sign_in }\n") if @html

      head = "class #{ResourceTemplates.camel(@plural)}Routes < Road\n"
      swap(text, head, "#{head}  same_origin_writes\n  before { halt 401, {error: \"sign_in_required\"} if Authentication.account.nil? }\n\n")
    end

    def own(text)
      gate = @html ? "  before { Authentication.require_sign_in }\n" : "if Authentication.account.nil? }\n"
      text = swap(text, gate, "#{gate}\n  def self.mine = #{@model}.where(account_id: Authentication.account.id)\n")
      text = swap(text, "#{@model}.order(:id)", "mine.order(:id)")
      text = swap(text, "#{@model}[id]", "mine.where(id: id).first")
      text.gsub(/^( *)record = #{@model}\.new\(attrs\)\n/) { |line| "#{line}#{Regexp.last_match(1)}record.account_id = Authentication.account.id\n" }
    end

    def json_checks(fields)
      record = fields.to_h { |f| [f.name, f.sample_create] }
      change = { fields.first.name => fields.first.sample_update }
      <<~RUBY
        # Sends JSON as this browser.
        class Browser
          def json(method, path, body, site: "same-origin")
            headers = { "Content-Type" => "application/json", "Cookie" => cookie, "Sec-Fetch-Site" => site }
            keep(@client.request(method, path, headers: headers, body: body))
          end
        end

        record = #{JSON.generate(record).inspect}
        change = #{JSON.generate(change).inspect}
        check "a visitor cannot read", [visitor.get("/#{@plural}").status, visitor.get("/#{@plural}/1").status], [401, 401]
        check "or write", visitor.json("POST", "/#{@plural}", record).status, 401
        created = ada.json("POST", "/#{@plural}", record)
        check "create", [created.status, JSON.parse(created.body).key?("account_id")], [201, false]
        check "from another site", ada.json("POST", "/#{@plural}", record, site: "cross-site").status, 422
        check "a field that is not permitted", ada.json("POST", "/#{@plural}", #{JSON.generate(record.merge("account_id" => 2)).inspect}).status, 422
        check "list", JSON.parse(ada.get("/#{@plural}").body).length, 1
        #{owner? ? other_json : shared_json}
        check "update", ada.json("PATCH", "/#{@plural}/1", change).status, 200
        check "replace", ada.json("PUT", "/#{@plural}/1", record).status, 200
        check "delete", [ada.json("DELETE", "/#{@plural}/1", "").status, #{@model}.count], [204, 0]
      RUBY
    end

    def other_json
      <<~RUBY.chomp
        check "someone else's list", bob.get("/#{@plural}").body, "[]"
        check "someone else cannot read it", bob.get("/#{@plural}/1").status, 404
        before = #{@model}.first.to_api.to_s
        refused = [bob.json("PATCH", "/#{@plural}/1", change), bob.json("PUT", "/#{@plural}/1", record), bob.json("DELETE", "/#{@plural}/1", "")]
        check "or change or delete it", [refused.map { |response| response.status }, #{@model}.first.to_api.to_s == before], [[404, 404, 404], true]
      RUBY
    end

    def shared_json = %(check "others who are signed in read it", bob.get("/#{@plural}/1").status, 200)

    def html_checks(fields)
      record = fields.to_h { |f| [f.name, f.sample_form_create] }
      <<~RUBY
        record = #{record.inspect}
        change = #{fields.to_h { |f| [f.name, f.sample_form_update] }.inspect}
        page = "/#{@plural}/new"
        away = visitor.get("/#{@plural}/1")
        check "a visitor signs in first", [away.status, away.header("location")], [303, "/session/new?to=%2F#{@plural}%2F1"]
        check "and cannot write", [visitor.post("/#{@plural}", record, page: "/session/new").status, #{@model}.count], [303, 0]
        created = ada.post("/#{@plural}", record, page: page)
        check "create", [created.status, created.header("location")], [303, "/#{@plural}/1"]
        check "from another site", ada.post("/#{@plural}", record, page: page, site: "cross-site").status, 422
        check "a field that is not permitted", ada.post("/#{@plural}", record.merge("account_id" => "2"), page: page).status, 422
        check "list", ada.get("/#{@plural}").body.include?("/#{@plural}/1"), true
        #{owner? ? other_html : shared_html}
        check "edit", ada.get("/#{@plural}/1/edit").status, 200
        check "update", ada.post("/#{@plural}/1", change, page: page).status, 303
        check "delete", [ada.post("/#{@plural}/1/delete", {}, page: page).status, #{@model}.count], [303, 0]
      RUBY
    end

    def other_html
      <<~RUBY.chomp
        check "someone else's list", bob.get("/#{@plural}").body.include?("/#{@plural}/1"), false
        check "someone else cannot read it", [bob.get("/#{@plural}/1").status, bob.get("/#{@plural}/1/edit").status], [404, 404]
        before = #{@model}.first.to_api.to_s
        refused = [bob.post("/#{@plural}/1", change, page: page), bob.post("/#{@plural}/1/delete", {}, page: page)]
        check "or change or delete it", [refused.map { |response| response.status }, #{@model}.first.to_api.to_s == before], [[404, 404], true]
      RUBY
    end

    def shared_html = %(check "others who are signed in read it", bob.get("/#{@plural}/1").status, 200)
  end
end
