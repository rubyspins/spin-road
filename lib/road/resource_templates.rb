# Pure source templates for `road generate resource`: migration, Spinoff::Model, JSON and
# HTML Road routes, ERB views, and CRuby + native tests. No filesystem IO.
# CRuby only, never required by an app.
require "json"

class Road
  module ResourceTemplates
    def self.camel(name) = name.split("_").map(&:capitalize).join

    def self.render_migration(plan, plural, fields, access, lists)
      body = [
        "schema.create_table(:#{plural}) do |t|",
        "  t.primary_key :id",
        *access.migration_lines,
        *fields.map { |f| "  #{f.migration_line}" },
        "end",
        *access.index_lines,
        *lists.index_lines(plural, access)
      ]
      plan.source(body)
    end

    def self.render_model(model_class, plural, app_module, fields, html:)
      permitted = fields.map { |f| f.name.inspect }.join(", ")
      col_lines = fields.map { |f| "  #{f.column_line}" }.join("\n")
      api_pairs = ["id: id", *fields.map { |f| "#{f.name}: #{f.api_expr}" }].join(", ")
      validate_lines = fields.select { |f| f.required? && (f.type == :string || f.type == :text) }.map do |f|
        "    errors.add(:#{f.name}, \"is required\") if #{f.name}.is_a?(String) && #{f.name}.strip.empty?"
      end
      validate_block = if validate_lines.empty?
                         ""
                       else
                         "\n  def validate\n#{validate_lines.join("\n")}\n  end\n"
                       end
      permit_body = fields.flat_map(&:permit_json_lines).join("\n")
      form_methods = if html
                       permit_form_body = fields.flat_map(&:permit_form_lines).join("\n")
                       form_pairs = fields.map { |f| "#{f.name.inspect} => #{f.form_value_expr}" }.join(", ")
                       <<~RUBY

                           # Picks only PERMITTED keys from HTML form params (ignoring _csrf); returns [attrs, errors].
                           def self.permit_form(form, partial: false)
                             return [{}, {"body" => "must be a form submission"}] unless form.is_a?(Hash)
                             unknown = form.keys.reject { |key| key == "_csrf" || PERMITTED.include?(key) }
                             unless unknown.empty?
                               fields = {}
                               unknown.each { |key| fields[key] = "is not permitted" }
                               return [{}, fields]
                             end
                             attrs = {}
                             fields = {}
                         #{permit_form_body}
                             [attrs, fields]
                           end

                           def self.form_values(record)
                             {#{form_pairs}}
                           end
                       RUBY
                     else
                       ""
                     end

      <<~RUBY
        # #{model_class}: editable Spinoff::Model for the #{plural} table.
        # Columns stay literal so CRuby and Spinel native builds share the same file.
        class #{model_class} < Spinoff::Model
          PERMITTED = [#{permitted}].freeze

          def self.db = #{app_module}.db

          table :#{plural}
          column :id, :integer
        #{col_lines}
        #{validate_block}
          def to_api
            {#{api_pairs}}
          end

          # Picks only PERMITTED keys from a JSON Hash; returns [attrs, errors].
          # Unknown keys are refused so unpermitted fields cannot be silently ignored or written.
          def self.permit(body, partial: false)
            return [{}, {"body" => "must be a JSON object"}] unless body.is_a?(Hash)
            unknown = body.keys.reject { |key| PERMITTED.include?(key) }
            unless unknown.empty?
              fields = {}
              unknown.each { |key| fields[key] = "is not permitted" }
              return [{}, fields]
            end
            attrs = {}
            fields = {}
        #{permit_body}
            [attrs, fields]
          end
        #{form_methods}
          def self.error_fields(record)
            fields = {}
            (PERMITTED + ["base"]).each do |name|
              msgs = record.errors.on(name)
              fields[name] = msgs.join(", ") unless msgs.empty?
            end
            fields
          end
        end
      RUBY
    end

    def self.render_json_routes(routes_class, model_class, plural)
      <<~RUBY
        # #{routes_class}: editable JSON CRUD routes mounted at /#{plural}.
        # Add app authorization (for example a `before` filter) before exposing write routes publicly.
        class #{routes_class} < Road
          get "" do
            page = #{model_class}.order(:id).page(page_number, per: 25)
            link_pages page # the Link header says where the next page is
            page.rows.map { |record| record.to_api }
          end

          get "/:id(int)" do |id|
            record = #{model_class}[id]
            halt 404, {error: "not_found"} if record.nil?
            record.to_api
          end

          post "" do
            attrs, fields = #{model_class}.permit(json_body)
            halt 422, {error: "invalid", fields: fields} unless fields.empty?
            record = #{model_class}.new(attrs)
            halt 422, {error: "invalid", fields: #{model_class}.error_fields(record)} unless record.valid?
            record.save
            status 201
            record.to_api
          end

          patch "/:id(int)" do |id|
            record = #{model_class}[id]
            halt 404, {error: "not_found"} if record.nil?
            attrs, fields = #{model_class}.permit(json_body, partial: true)
            halt 422, {error: "invalid", fields: fields} unless fields.empty?
            record.set(attrs)
            halt 422, {error: "invalid", fields: #{model_class}.error_fields(record)} unless record.valid?
            record.save
            record.to_api
          end

          put "/:id(int)" do |id|
            record = #{model_class}[id]
            halt 404, {error: "not_found"} if record.nil?
            attrs, fields = #{model_class}.permit(json_body, partial: false)
            halt 422, {error: "invalid", fields: fields} unless fields.empty?
            record.set(attrs)
            halt 422, {error: "invalid", fields: #{model_class}.error_fields(record)} unless record.valid?
            record.save
            record.to_api
          end

          delete "/:id(int)" do |id|
            record = #{model_class}[id]
            halt 404, {error: "not_found"} if record.nil?
            record.destroy
            status 204
            nil
          end
        end
      RUBY
    end

    def self.render_html_routes(routes_class, model_class, plural, _fields)
      title_plural = camel(plural)
      <<~RUBY
        # #{routes_class}: editable HTML CRUD routes mounted at /#{plural}, refusing forms from other sites.
        # Add app authorization (for example a `before` filter) before exposing write routes publicly.
        class #{routes_class} < Road
          same_origin_writes
          csrf_protection

          get "" do
            page = #{model_class}.order(:id).page(page_number, per: 25)
            previous_href = page_href(page.previous_page)
            next_href = page_href(page.next_page)
            # Bound outside the layout block: Spinel befde675d raises NameError on bare csrf_tag
            # inside a nested block on a Road subclass when spinoff/model is also required.
            tag = csrf_tag
            html Views.layout(title: #{title_plural.inspect}) { Views.#{plural}_index(records: page.rows, csrf_tag: tag, previous_href: previous_href, next_href: next_href) }
          end

          get "/new" do
            f = form_for(values: {}, errors: {})
            html Views.layout(title: "New #{model_class}") { Views.#{plural}_form(form: f, action: "/#{plural}", heading: "New #{model_class}", submit_label: "Create") }
          end

          post "" do
            attrs, fields = #{model_class}.permit_form(form)
            if !fields.empty?
              status 422
              f = form_for(values: form, errors: fields)
              html Views.layout(title: "New #{model_class}") { Views.#{plural}_form(form: f, action: "/#{plural}", heading: "New #{model_class}", submit_label: "Create") }
            else
              record = #{model_class}.new(attrs)
              if !record.valid?
                status 422
                f = form_for(values: form, errors: #{model_class}.error_fields(record))
                html Views.layout(title: "New #{model_class}") { Views.#{plural}_form(form: f, action: "/#{plural}", heading: "New #{model_class}", submit_label: "Create") }
              else
                record.save
                redirect "/#{plural}/\#{record.id}", 303
              end
            end
          end

          get "/:id(int)" do |id|
            record = #{model_class}[id]
            halt 404, "Not found" if record.nil?
            tag = csrf_tag
            html Views.layout(title: "#{model_class} \#{record.id}") { Views.#{plural}_show(record: record, csrf_tag: tag) }
          end

          get "/:id(int)/edit" do |id|
            record = #{model_class}[id]
            halt 404, "Not found" if record.nil?
            f = form_for(values: #{model_class}.form_values(record), errors: {})
            html Views.layout(title: "Edit #{model_class} \#{record.id}") { Views.#{plural}_form(form: f, action: "/#{plural}/\#{record.id}", heading: "Edit #{model_class} \#{record.id}", submit_label: "Save") }
          end

          post "/:id(int)" do |id|
            record = #{model_class}[id]
            halt 404, "Not found" if record.nil?
            attrs, fields = #{model_class}.permit_form(form)
            if !fields.empty?
              status 422
              f = form_for(values: form, errors: fields)
              html Views.layout(title: "Edit #{model_class} \#{record.id}") { Views.#{plural}_form(form: f, action: "/#{plural}/\#{record.id}", heading: "Edit #{model_class} \#{record.id}", submit_label: "Save") }
            else
              record.set(attrs)
              if !record.valid?
                status 422
                f = form_for(values: form, errors: #{model_class}.error_fields(record))
                html Views.layout(title: "Edit #{model_class} \#{record.id}") { Views.#{plural}_form(form: f, action: "/#{plural}/\#{record.id}", heading: "Edit #{model_class} \#{record.id}", submit_label: "Save") }
              else
                record.save
                redirect "/#{plural}/\#{record.id}", 303
              end
            end
          end

          post "/:id(int)/delete" do |id|
            record = #{model_class}[id]
            halt 404, "Not found" if record.nil?
            record.destroy
            redirect "/#{plural}", 303
          end
        end
      RUBY
    end

    def self.render_layout_erb(app_module)
      <<~ERB
        <%# locals: (title:) %>
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <title><%= title %> · #{app_module}</title>
        </head>
        <body>
          <main><%= yield %></main>
        </body>
        </html>
      ERB
    end

    def self.render_index_erb(model_class, plural, fields)
      title_plural = camel(plural)
      first_field = fields.first
      summary_expr = first_field.type == :date || first_field.type == :datetime ? "record.stored(#{first_field.name.inspect})" : "record.#{first_field.name}"
      <<~ERB
        <%# locals: (records:, csrf_tag:, previous_href:, next_href:) %>
        <h1>#{title_plural}</h1>
        <p><a href="/#{plural}/new">New #{model_class}</a></p>
        <ul>
        <% records.each do |record| %>
          <li>
            <a href="/#{plural}/<%= record.id %>"><%= #{summary_expr} %></a>
            <form method="post" action="/#{plural}/<%= record.id %>/delete">
              <%== csrf_tag %>
              <button type="submit">Delete</button>
            </form>
          </li>
        <% end %>
        </ul>
        <% if previous_href || next_href %>
        <nav aria-label="Pages">
          <% if previous_href %><a href="<%= previous_href %>" rel="prev">Previous</a><% end %>
          <% if next_href %><a href="<%= next_href %>" rel="next">Next</a><% end %>
        </nav>
        <% end %>
      ERB
    end

    def self.render_show_erb(model_class, plural, fields)
      dt_dd = fields.map do |f|
        val_expr = case f.type
                   when :date, :datetime then "record.stored(#{f.name.inspect})"
                   when :json then "record.#{f.name}.nil? ? \"\" : JSON.generate(record.#{f.name})"
                   else "record.#{f.name}"
                   end
        "  <dt>#{f.label}</dt><dd><%= #{val_expr} %></dd>"
      end.join("\n")
      <<~ERB
        <%# locals: (record:, csrf_tag:) %>
        <h1>#{model_class} #<%= record.id %></h1>
        <dl>
        #{dt_dd}
        </dl>
        <p><a href="/#{plural}/<%= record.id %>/edit">Edit</a> · <a href="/#{plural}">Back</a></p>
        <form method="post" action="/#{plural}/<%= record.id %>/delete">
          <%== csrf_tag %>
          <button type="submit">Delete</button>
        </form>
      ERB
    end

    def self.render_form_erb(plural, fields)
      controls = fields.map(&:form_control_erb).join("\n")
      <<~ERB
        <%# locals: (form:, action:, heading:, submit_label:) %>
        <h1><%= heading %></h1>
        <%== form.errors_summary %>
        <%== form.open(action, method: "post") %>
        #{controls}
          <%== form.submit(submit_label) %>
        <%== form.close %>
        <p><a href="/#{plural}">Back</a></p>
      ERB
    end

    def self.render_json_test(model_class, plural, app_info, fields)
      app_module = app_info[:app_module]
      app_class = app_info[:app_class]

      create_hash = {}
      fields.each { |f| create_hash[f.name] = f.sample_create }
      first = fields.first
      update_hash = { first.name => first.sample_update }
      expected_created = { "id" => 1 }.merge(create_hash)
      expected_updated = expected_created.merge(update_hash)
      unknown_hash = create_hash.merge("unexpected_field" => "nope")

      invalid_target = fields.find { |f| !f.null? || f.type != :json }
      invalid_body, invalid_key = if invalid_target
                                    [JSON.generate(create_hash.merge(invalid_target.name => invalid_target.sample_invalid_json)),
                                     invalid_target.name]
                                  else
                                    ["[]", "body"]
                                  end

      <<~RUBY
        # #{model_class} CRUD test: runs on CRuby and as a native binary via bin/check.
        require_relative "../app"
        require "road/testing"

        $failures = 0

        def check(label, actual, expected)
          ok = actual == expected
          $failures += 1 unless ok
          puts "\#{ok ? "ok  " : "FAIL"} \#{label}: \#{actual}\#{ok ? "" : " (expected \#{expected})"}"
        end

        path = "build/#{plural}_test.sqlite3" # never the app's own database, which this would delete
        Dir.mkdir("build") unless Dir.exist?("build")
        [path, "\#{path}-wal", "\#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
        #{app_module}.path = path
        latest = Spinoff.migrations.map { |m| m.version }.max
        check "migrate to the latest version", #{app_module}.migrate, latest
        check "every migration file is in db/migrations.rb", Spinoff::Migrator.missing("db/migrations").length, 0
        check "models match schema", Spinoff::Model.problems, []

        client = Road::Testing::Client.new(#{app_class})
        json = {"Content-Type" => "application/json"}

        empty_list = client.get("/#{plural}")
        check "list empty", "\#{empty_list.status} \#{empty_list.body}", "200 []"

        created = client.request("POST", "/#{plural}", headers: json, body: #{JSON.generate(create_hash).inspect})
        check "create", created.status, 201
        check "create body", JSON.parse(created.body), #{expected_created.inspect}

        listed = client.get("/#{plural}")
        check "list", listed.status, 200
        check "list body", JSON.parse(listed.body), [#{expected_created.inspect}]
        beyond = client.get("/#{plural}?page=2")
        check "page after the last", "\#{beyond.status} \#{beyond.body} \#{beyond.header("link")}", '200 [] <?>; rel="prev"'

        shown = client.get("/#{plural}/1")
        check "show", shown.status, 200
        check "show body", JSON.parse(shown.body), #{expected_created.inspect}

        missing = client.get("/#{plural}/999")
        check "missing id", "\#{missing.status} \#{missing.body}", '404 {"error":"not_found"}'

        bad_id = client.get("/#{plural}/not-an-id")
        check "typed id rejects non-integer", bad_id.status, 404

        invalid = client.request("POST", "/#{plural}", headers: json, body: #{invalid_body.inspect})
        check "invalid input status", invalid.status, 422
        check "invalid input field", JSON.parse(invalid.body)["fields"].key?(#{invalid_key.inspect}), true

        unknown = client.request("POST", "/#{plural}", headers: json, body: #{JSON.generate(unknown_hash).inspect})
        check "unknown field status", unknown.status, 422
        check "unknown field error", JSON.parse(unknown.body)["fields"]["unexpected_field"], "is not permitted"

        updated = client.request("PATCH", "/#{plural}/1", headers: json, body: #{JSON.generate(update_hash).inspect})
        check "update", updated.status, 200
        check "update body", JSON.parse(updated.body), #{expected_updated.inspect}

        after_update = client.get("/#{plural}/1")
        check "show after update", JSON.parse(after_update.body), #{expected_updated.inspect}

        deleted = client.request("DELETE", "/#{plural}/1")
        check "delete", deleted.status, 204

        gone = client.get("/#{plural}/1")
        check "missing after delete", gone.status, 404

        missing_delete = client.request("DELETE", "/#{plural}/999")
        check "delete missing", missing_delete.status, 404

        puts $failures == 0 ? "all checks pass" : "\#{$failures} checks failed"
        exit($failures == 0 ? 0 : 1)
      RUBY
    end

    def self.render_html_test(model_class, plural, app_info, fields)
      app_module = app_info[:app_module]
      app_class = app_info[:app_class]

      text_field = fields.find { |f| f.type == :string || f.type == :text }
      create_pairs = {}
      fields.each do |f|
        create_pairs[f.name] = f == text_field ? "<script>alert(1)</script>" : f.sample_form_create
      end
      update_pairs = {}
      fields.each { |f| update_pairs[f.name] = f.sample_form_update }
      first = fields.first
      invalid_target = fields.find { |f| !f.null? || f.type != :text }
      invalid_check = if invalid_target
                        bad_val = invalid_target.null? && invalid_target.type == :string ? ("a" * 256) : invalid_target.sample_invalid_form
                        invalid_pairs = create_pairs.merge(invalid_target.name => bad_val)
                        <<~RUBY
                          invalid = client.request("POST", "/#{plural}", headers: authed, body: encode_form(#{invalid_pairs.inspect}.merge("_csrf" => csrf)))
                          check "invalid input status", invalid.status, 422
                        RUBY
                      else
                        ""
                      end
      unknown_pairs = create_pairs.merge("unexpected_field" => "nope")
      updated_snippet = first.type == :json ? "false" : first.sample_update.to_s

      escape_checks = if text_field
                        <<~RUBY
                          check "show escapes HTML", shown.body.include?("&lt;script&gt;alert(1)&lt;/script&gt;") && !shown.body.include?("<script>"), true
                          check "index escapes HTML", listed.body.include?("&lt;script&gt;alert(1)&lt;/script&gt;") && !listed.body.include?("<script>"), true
                        RUBY
                      else
                        ""
                      end

      <<~RUBY
        # #{model_class} HTML CRUD test: runs on CRuby and as a native binary via bin/check.
        require_relative "../app"
        require "road/testing"

        $failures = 0

        def check(label, actual, expected)
          ok = actual == expected
          $failures += 1 unless ok
          puts "\#{ok ? "ok  " : "FAIL"} \#{label}: \#{actual}\#{ok ? "" : " (expected \#{expected})"}"
        end

        def encode_form(pairs)
          pairs.map { |k, v| "\#{Road.query_component(k)}=\#{Road.query_component(v)}" }.join("&")
        end

        path = "build/#{plural}_test.sqlite3" # never the app's own database, which this would delete
        Dir.mkdir("build") unless Dir.exist?("build")
        [path, "\#{path}-wal", "\#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
        #{app_module}.path = path
        latest = Spinoff.migrations.map { |m| m.version }.max
        check "migrate to the latest version", #{app_module}.migrate, latest
        check "every migration file is in db/migrations.rb", Spinoff::Migrator.missing("db/migrations").length, 0
        check "models match schema", Spinoff::Model.problems, []

        client = Road::Testing::Client.new(#{app_class})
        form_type = "application/x-www-form-urlencoded"

        no_csrf = client.request("POST", "/#{plural}", headers: {"Content-Type" => form_type}, body: encode_form(#{create_pairs.inspect}))
        check "create without CSRF rejected", no_csrf.status, 403

        new_page = client.get("/#{plural}/new")
        check "new form", new_page.status, 200
        cookie = new_page.header("set-cookie").split(";", 2).first
        csrf = new_page.body[/name="_csrf" value="([^"]+)"/, 1]
        check "csrf token rendered", !csrf.nil? && !csrf.empty?, true
        authed = {"Content-Type" => form_type, "Cookie" => cookie}

        bad_csrf = client.request("POST", "/#{plural}", headers: authed, body: encode_form(#{create_pairs.inspect}.merge("_csrf" => "wrong")))
        check "create with wrong CSRF rejected", bad_csrf.status, 403

        elsewhere = client.request("POST", "/#{plural}", headers: authed.merge("Sec-Fetch-Site" => "cross-site"), body: encode_form(#{create_pairs.inspect}.merge("_csrf" => csrf)))
        check "create from another site rejected", elsewhere.status, 422

        created = client.request("POST", "/#{plural}", headers: authed, body: encode_form(#{create_pairs.inspect}.merge("_csrf" => csrf)))
        check "create redirects", created.status, 303
        check "create location", created.header("location"), "/#{plural}/1"

        shown = client.get("/#{plural}/1")
        check "show", shown.status, 200
        listed = client.get("/#{plural}")
        check "index", listed.status, 200
        beyond = client.get("/#{plural}?page=2")
        check "page after the last", beyond.status == 200 && beyond.body.include?('rel="prev"'), true
        #{escape_checks.rstrip}
        missing = client.get("/#{plural}/999")
        check "missing id", missing.status, 404

        #{invalid_check.rstrip}

        unknown = client.request("POST", "/#{plural}", headers: authed, body: encode_form(#{unknown_pairs.inspect}.merge("_csrf" => csrf)))
        check "unknown field status", unknown.status, 422

        edit_page = client.get("/#{plural}/1/edit")
        check "edit form", edit_page.status, 200

        updated = client.request("POST", "/#{plural}/1", headers: authed, body: encode_form(#{update_pairs.inspect}.merge("_csrf" => csrf)))
        check "update redirects", updated.status, 303
        after_update = client.get("/#{plural}/1")
        check "show after update", after_update.body.include?(#{updated_snippet.inspect}), true

        delete_no_csrf = client.request("POST", "/#{plural}/1/delete", headers: {"Content-Type" => form_type})
        check "delete without CSRF rejected", delete_no_csrf.status, 403

        deleted = client.request("POST", "/#{plural}/1/delete", headers: authed, body: encode_form({"_csrf" => csrf}))
        check "delete redirects", deleted.status, 303

        gone = client.get("/#{plural}/1")
        check "missing after delete", gone.status, 404

        puts $failures == 0 ? "all checks pass" : "\#{$failures} checks failed"
        exit($failures == 0 ? 0 : 1)
      RUBY
    end
  end
end
