# What `road generate resource --controller` writes in place of routes with blocks: a controller,
# ApplicationController when the app has none, the views that read its instance variables, and the
# changes to the model and its test.
# No filesystem IO. CRuby only, never required by an app.
require_relative "controllers/names"

class Road
  module ControllerTemplates
    ACTIONS = %w[index show create update destroy].freeze
    PERMIT = /^  # Picks only PERMITTED keys from a JSON.*?(?=^  (?:# Picks only PERMITTED keys from HTML|def self\.error_fields))/m
    NOT_PERMITTED = /^check "a field that is not permitted", ada\.json\("POST", "([^"]+)", (.*)\)\.status, 422\n/
    UNKNOWN = /^unknown = .*?\n\n/m

    def self.application_controller
      <<~RUBY
        # What every controller has. Put a before_action for all of them here.
        class ApplicationController < Road::Controller
          private

          def not_found = render(json: { error: "not_found" }, status: :not_found)
        end
      RUBY
    end

    # Names whose instance variable a controller, or a generated one with pages, has another use for.
    TAKEN = %w[endpoint params path_values performed].freeze
    TAKEN_BY_PAGES = %w[form title].freeze

    # Why the record cannot have this name, or nil.
    def self.problem(plural, html:)
      record = Controllers::Names.singular(plural)
      return unless TAKEN.include?(record) || (html && TAKEN_BY_PAGES.include?(record))

      "a controller uses @#{record} itself: choose another name than #{record}"
    end

    # The lines of app.rb for the resource. A form can only send GET and POST.
    def self.app_lines(plural, access)
      guards = []
      guards << "    same_origin_writes # refuses other sites\n" if access.html || !access.public?
      guards << "    csrf_protection\n" if access.html
      lines = guards.empty? ? [] : ["  on \"/#{plural}\" do\n", *guards, "  end\n"]
      return [*lines, "  resources :#{plural}, only: %i[#{ACTIONS.join(" ")}], param: \"id(int)\"\n"] unless access.html

      [*lines, "  resources :#{plural}, except: %i[update destroy], param: \"id(int)\"\n",
       "  post \"/#{plural}/:id(int)\", to: \"#{plural}#update\" # a form sends GET or POST\n",
       "  post \"/#{plural}/:id(int)/delete\", to: \"#{plural}#destroy\"\n"]
    end

    def self.controller(access, fields, lists)
      model = access.model
      record = Controllers::Names.singular(access.plural)
      <<~RUBY
        #{about(access)}
        class #{Controllers::Names.controller(access.plural)} < ApplicationController
        #{"  before_action :require_login\n" unless access.public?}  before_action :set_#{record}, only: %i[show update destroy]

          def index
        #{json_rows(model, source(access), lists)}
            Road.link_pages page # the Link header says where the next page is
            render json: page.rows
          end

          def show
            render json: @#{record}
          end

          def create
            @#{record} = #{model}.new(#{record}_params.to_h)
        #{"    @#{record}.account_id = Authentication.account.id\n" if access.owner?}    save_and_render :created
          end

          def update
            @#{record}.set(#{record}_params.to_h)
            save_and_render :ok
          end

          def destroy
            @#{record}.destroy
            head :no_content
          end

          private
        #{private_start(access, record, 'render(json: { error: "sign_in_required" }, status: :unauthorized) if Authentication.account.nil?')}
            not_found if @#{record}.nil?
          end

          def #{record}_params
            params.expect(#{record}: #{filters(fields)})
          end

          def save_and_render(status)
            unless @#{record}.valid?
              return render json: { error: "invalid", fields: #{model}.error_fields(@#{record}) }, status: :unprocessable_entity
            end

            @#{record}.save
            render json: @#{record}, status: status
          end
        end
      RUBY
    end

    def self.html_controller(access, lists)
      model = access.model
      plural = access.plural
      record = Controllers::Names.singular(plural)
      <<~RUBY
        #{about(access)}
        class #{Controllers::Names.controller(plural)} < ApplicationController
          include Views::Actions

        #{"  before_action :require_login\n" unless access.public?}  before_action :set_#{record}, only: %i[show edit update destroy]

          def index
            @title = #{ResourceTemplates.camel(plural).inspect}
        #{html_rows(model, source(access), lists)}
          end

          def show
            @title = "#{model} \#{@#{record}.id}"
          end

          def new
            @title = "New #{model}"
            @form = Road.form_for(values: {}, errors: {})
          end

          def create
            @title = "New #{model}"
            @#{record} = #{model}.new({})
        #{"    @#{record}.account_id = Authentication.account.id\n" if access.owner?}    save_or_render :new
          end

          def edit
            @title = "Edit #{model} \#{@#{record}.id}"
            @form = Road.form_for(values: #{model}.form_values(@#{record}), errors: {})
          end

          def update
            @title = "Edit #{model} \#{@#{record}.id}"
            save_or_render :edit
          end

          def destroy
            @#{record}.destroy
            redirect_to "/#{plural}", status: :see_other
          end

          private
        #{private_start(access, record, "Authentication.require_sign_in")}
            render plain: "Not found", status: :not_found if @#{record}.nil?
          end

          # Saves what the form sent, or shows the form again with what is wrong.
          def save_or_render(template)
            attrs, errors = #{model}.permit_form(Road.form)
            @#{record}.set(attrs)
            errors = #{model}.error_fields(@#{record}) if errors.empty? && !@#{record}.valid?
            unless errors.empty?
              @form = Road.form_for(values: Road.form, errors: errors)
              return render template, status: :unprocessable_entity
            end

            @#{record}.save
            redirect_to "/#{plural}/\#{@#{record}.id}", status: :see_other
          end
        end
      RUBY
    end

    def self.about(access)
      return "# Who may use these actions is up to you: everyone may, until a before_action stops them." if access.public?

      (access.owner? ? ResourceAccess::OWN : ResourceAccess::SHARED).chomp
    end

    def self.source(access) = access.owner? ? "mine" : access.model

    # What is above the last line of set_book: who is signed in, and which records are theirs.
    def self.private_start(access, record, login)
      lines = []
      lines.push("", "  def require_login", "    #{login}", "  end") unless access.public?
      lines.push("", "  def mine = #{access.model}.where(account_id: Authentication.account.id)") if access.owner?
      find = access.owner? ? "mine.where(id: params[:id]).first" : "#{access.model}[params[:id]]"
      lines.push("", "  def set_#{record}", "    @#{record} = #{find}").join("\n")
    end

    def self.json_rows(model, source, lists)
      return "    page = #{source}.order(:id).page(Road.page_number, per: 25)" if lists.none?

      <<~RUBY.chomp.gsub(/^(?=.)/, "    ")
        rows, fields = #{model}.list(#{source}.order(:id), Road.query)
        return render json: { error: "invalid", fields: fields }, status: :unprocessable_entity unless fields.empty?

        page = rows.page(Road.page_number, per: 25)
      RUBY
    end

    def self.html_rows(model, source, lists)
      return "    @page = #{source}.order(:id).page(Road.page_number, per: 25)" if lists.none?

      <<~RUBY.chomp.gsub(/^(?=.)/, "    ")
        rows, errors = #{model}.list(#{source}.order(:id), Road.query)
        @form = Road.form_for(values: Road.query, errors: errors)
        @page = rows.page(Road.page_number, per: 25)
        render :index, status: errors.empty? ? :ok : :unprocessable_entity
      RUBY
    end

    # The views of routes with blocks, reading the controller's instance variables. form.erb stays
    # as it is: new.erb and edit.erb pass it what it needs.
    def self.views(access, app_module, index:, show:, form:)
      plural = access.plural
      model = access.model
      record = Controllers::Names.singular(plural)
      index = swap(swap(index, "records.each", "@page.rows.each"), "<%== csrf_tag %>", "<%== Road.csrf_tag %>")
      index = index.gsub("<%== form.", "<%== @form.")
      %w[previous next].each { |side| index = swap(index, "#{side}_href", "Road.page_href(@page.#{side}_page)") }
      show = swap(show, "<%== csrf_tag %>", "<%== Road.csrf_tag %>").gsub(/\brecord\./, "@#{record}.")
      {
        "#{plural}/index.erb" => without_locals(index), "#{plural}/show.erb" => without_locals(show), "#{plural}/form.erb" => form,
        "#{plural}/new.erb" => form_view(plural, "/#{plural}", "New #{model}", "Create"),
        "#{plural}/edit.erb" => form_view(plural, "/#{plural}/\#{@#{record}.id}", "Edit #{model} \#{@#{record}.id}", "Save"),
        "layouts/application.erb" => swap(without_locals(ResourceTemplates.render_layout_erb(app_module)), "<%= title %>", "<%= @title %>")
      }
    end

    def self.form_view(plural, action, heading, submit)
      "<%== Views.#{plural}_form(form: @form, action: \"#{action}\", heading: \"#{heading}\", submit_label: \"#{submit}\") %>\n"
    end

    def self.without_locals(text)
      raise ArgumentError, "the view template has no locals" unless text.start_with?("<%# locals:")

      text.lines.drop(1).join
    end

    # A template that has changed must not go unnoticed.
    def self.swap(text, from, to)
      raise ArgumentError, "the resource template has no #{from.inspect}" unless text.include?(from)

      text.gsub(from) { to }
    end

    # A json column takes what is inside an object as it is.
    def self.filters(fields)
      json, plain = fields.partition { |field| field.type == :json }
      return "%i[#{plain.map(&:name).join(" ")}]" if json.empty?

      "[#{[*plain.map { |field| ":#{field.name}" }, "{ #{json.map { |field| "#{field.name}: {}" }.join(", ")} }"].join(", ")}]"
    end

    # params.expect picks the fields, so the model needs no permit of its own.
    def self.model(text)
      raise ArgumentError, "the model template has no permit" unless text.match?(PERMIT)

      text.sub(PERMIT, "")
    end

    # As in Rails, a field that is not permitted is left out.
    def self.test(text, plural)
      swapped = text.sub(UNKNOWN) do |lines|
        "#{lines.lines.first}check \"unknown field is left out\", \"\#{unknown.status} \#{JSON.parse(unknown.body).key?(\"unexpected_field\")}\", \"201 false\"\n" \
          "empty = client.request(\"POST\", \"/#{plural}\", headers: json, body: \"{}\")\n" \
          "check \"nothing sent\", empty.status, 400\n\n"
      end
      raise ArgumentError, "the resource test has no check of an unknown field" if swapped == text

      swapped
    end

    # The same for a closed resource: the owner stays who it was.
    def self.access_test(text, access)
      raise ArgumentError, "the access test has no check of an unknown field" unless text.match?(NOT_PERMITTED)

      text.sub(NOT_PERMITTED) do
        path, body = Regexp.last_match.captures
        request = "ada.json(\"PATCH\", \"#{path}/1\", #{body}).status"
        next "check \"a field that is not permitted is left out\", #{request}, 200\n" unless access.owner?

        "check \"a field that is not permitted is left out\", [#{request}, #{access.model}.first.account_id], [200, 1]\n"
      end
    end
  end
end
