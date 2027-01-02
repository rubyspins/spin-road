# The list of a generated resource: `road generate resource ... --filter published --sort title`.
# Adds a `list` method to the model, which only narrows and orders the rows it is given, and
# writes the test of it. CRuby only, never required by an app.
require_relative "authentication_templates"

class Road
  class ResourceLists
    FILTERS = %i[string integer boolean date].freeze
    SORTS = (ResourceField::TYPES - %i[text json]).freeze
    TAKEN = %w[sort page rows params fields].freeze # names that the list uses itself

    def initialize(filters, sorts)
      @filter_names = filters
      @sort_names = sorts
      @filters = []
      @sorts = []
    end

    def none? = @filter_names.empty? && @sort_names.empty?

    # Finds the named fields. Returns why that is impossible, or nil.
    def choose(fields)
      @filters, problem = pick("--filter", @filter_names, fields, FILTERS)
      return problem if problem

      @sorts, problem = pick("--sort", @sort_names, fields, SORTS)
      return problem if problem

      taken = @filters.find { |f| TAKEN.include?(f.name) }
      "--filter cannot use #{taken.name}: a list uses that name itself" if taken
    end

    # An index for each order, and for each filter that narrows well: a boolean does not.
    def index_lines(plural, access)
      first = access.owner? ? [":account_id"] : []
      sorted = @sorts.map { |f| [*first, ":#{f.name}", ":id"] }
      filtered = (@filters - @sorts).reject { |f| f.type == :boolean }.map { |f| [*first, ":#{f.name}"] }
      (sorted + filtered).map { |columns| "schema.add_index :#{plural}, [#{columns.join(", ")}]" }
    end

    def model(text)
      return text if none?

      swap(text, "  # Picks only PERMITTED keys from a JSON Hash;", "#{list_method}\n  # Picks only PERMITTED keys from a JSON Hash;")
    end

    def routes(text, model_class, html:)
      return text if none?

      from = "    page = #{model_class}.order(:id).page(page_number, per: 25)\n"
      list = "    rows, fields = #{model_class}.list(#{model_class}.order(:id), query)\n"
      unless html
        return swap(text, from,
          "#{list}    halt 422, {error: \"invalid\", fields: fields} unless fields.empty?\n    page = rows.page(page_number, per: 25)\n")
      end

      text = swap(text, from,
        "#{list}    status 422 unless fields.empty?\n    page = rows.page(page_number, per: 25)\n    f = form_for(values: query, errors: fields)\n")
      swap(text, "_index(records: page.rows,", "_index(form: f, records: page.rows,")
    end

    def index_view(text, plural)
      return text if none?

      text = swap(text, "locals: (records:,", "locals: (form:, records:,")
      controls = @filters.map { |f| filter_control(f) }
      controls << sort_control unless @sorts.empty?
      swap(text, "<ul>\n", <<~ERB)
        <%== form.errors_summary %>
        <%== form.open("/#{plural}", method: "get") %>
        #{controls.join("\n")}
          <%== form.submit("Show") %>
        <%== form.close %>
        <ul>
      ERB
    end

    def test(app, access, fields)
      plural = access.plural
      <<~RUBY
        # The filters and order of /#{plural}: runs on CRuby and as a native binary via bin/check.
        #{test_setup(app, access)}

        def ids(response)
          #{access.html ? %(response.body.scan(/href="\\/#{plural}\\/(\\d+)"/).map { |found| found[0].to_i }) : %(JSON.parse(response.body).map { |record| record["id"] })}
        end

        def add(#{"owner, " if access.owner?}attrs)
          record = #{access.model}.new(attrs)
        #{"  record.account_id = owner\n" if access.owner?}  record.save
        end

        browser = Browser.new
        #{accounts(access)}first = #{attributes(fields, :sample_create)}
        last = #{attributes(fields, :sample_update)}
        add #{"1, " if access.owner?}first
        add #{"1, " if access.owner?}first # the same values: the id decides
        add #{"1, " if access.owner?}last
        #{"add 2, first # someone else's\n" if access.owner?}
        #{(filter_checks(plural) + sort_checks(plural)).join("\n")}

        #{page_checks(access)}
        puts $failures == 0 ? "all checks pass" : "\#{$failures} checks failed"
        exit($failures == 0 ? 0 : 1)
      RUBY
    end

    private

    def test_setup(app, access)
      name = "#{access.plural}_list"
      access.public? ? AuthenticationTemplates.plain_test_setup(app, name) : AuthenticationTemplates.test_setup(app, name)
    end

    # A template that has changed must not lose the filters without anyone noticing.
    def swap(text, from, to)
      raise ArgumentError, "the resource template has no #{from.inspect}" unless text.include?(from)

      text.sub(from) { to }
    end

    def pick(option, names, fields, types)
      found = names.map { |name| fields.find { |f| f.name == name } }
      missing = found.index(nil)
      return [[], "#{option} #{names[missing]}: there is no such field"] if missing

      wrong = found.find { |f| !types.include?(f.type) }
      return [found.uniq, nil] unless wrong

      [[], "#{option} cannot use #{wrong.name}, a #{wrong.type} field: it takes #{types.join(", ")}"]
    end

    def list_method
      lines = @filters.flat_map { |f| filter_lines(f) } + sort_lines
      <<~RUBY.gsub(/^(?=.)/, "  ")
        # Narrows and orders rows as params ask, such as ?#{example}; returns [rows, errors].
        # Only the columns written here reach the database.
        def self.list(rows, params)
          fields = {}
        #{lines.map { |line| "  #{line}" }.join("\n")}
          [rows, fields]
        end
      RUBY
    end

    def example
      parts = @filters.first(1).map { |f| "#{f.name}=#{Road.query_component(f.type == :boolean ? "true" : f.sample_create)}" }
      parts.concat(@sorts.first(1).map { |f| "sort=-#{f.name}" })
      parts.join("&")
    end

    def filter_lines(field)
      name = field.name
      head = "#{name} = params[#{name.inspect}].to_s"
      where = "rows = rows.where(#{name}: "
      case field.type
      when :boolean
        [head, "case #{name}", 'when ""', "  # not asked for",
         "when \"true\", \"1\" then #{where}true)", "when \"false\", \"0\" then #{where}false)",
         %(else fields[#{name.inspect}] = "must be true or false"), "end"]
      when :integer then [head, *checked(name, '/\A-?\d{1,18}\z/', "#{where}#{name}.to_i)", "must be a whole number")]
      when :date then [head, *checked(name, '/\A\d{4}-\d{2}-\d{2}\z/', "#{where}#{name})", "must be a date like 2026-12-31")]
      else [head, "#{where}#{name}) unless #{name}.empty?"]
      end
    end

    def checked(name, pattern, narrow, message)
      ["if #{name}.match?(#{pattern})", "  #{narrow}", "elsif !#{name}.empty?", "  fields[#{name.inspect}] = #{message.inspect}", "end"]
    end

    def sort_lines
      return [] if @sorts.empty?

      keys = @sorts.flat_map { |f| [f.name, "-#{f.name}"] }
      ['case params["sort"].to_s', 'when "" # as given',
       *@sorts.flat_map do |f|
         [%(when "#{f.name}" then rows = rows.reorder(:#{f.name}, :id)), %(when "-#{f.name}" then rows = rows.reorder(#{f.name}: :desc, id: :desc))]
       end,
       %(else fields["sort"] = "must be one of #{keys.join(", ")}"), "end"]
    end

    def filter_control(field)
      name = field.name.inspect
      label = field.label.inspect
      case field.type
      when :boolean then %(  <%== form.label(#{name}, #{label}) %><%== form.select(#{name}, [["", "Any"], ["true", "Yes"], ["false", "No"]]) %>)
      when :integer then %(  <%== form.field(#{name}, #{label}, type: "number") %>)
      when :date then %(  <%== form.field(#{name}, #{label}, type: "date") %>)
      else %(  <%== form.field(#{name}, #{label}) %>)
      end
    end

    def sort_control
      options = [["", "Oldest first"], *@sorts.flat_map { |f| [[f.name, f.label], ["-#{f.name}", "#{f.label}, reversed"]] }]
      %(  <%== form.label("sort", "Order") %><%== form.select("sort", #{options.inspect}) %>)
    end

    def accounts(access)
      return "" if access.public?

      <<~RUBY
        ["ada@example.com", "bob@example.com"].each { |email| Authentication.create(email, "correct horse battery") }
        browser.sign_in("ada@example.com", "correct horse battery")
      RUBY
    end

    def attributes(fields, sample) = "{#{fields.map { |f| "#{f.name}: #{f.public_send(sample).inspect}" }.join(", ")}}"

    def filter_checks(plural)
      @filters.flat_map do |f|
        value = f.type == :boolean ? "true" : Road.query_component(f.sample_create)
        checks = [%(check "only #{f.name}", ids(browser.get("/#{plural}?#{f.name}=#{value}")), [1, 2]),
                  %(check "an empty #{f.name}", ids(browser.get("/#{plural}?#{f.name}=")), [1, 2, 3])]
        checks << %(check "a wrong #{f.name}", browser.get("/#{plural}?#{f.name}=nope").status, 422) unless f.type == :string
        checks
      end
    end

    def sort_checks(plural)
      checks = @sorts.flat_map do |f|
        # false comes before true, and the last record has false.
        up, down = f.type == :boolean ? [[3, 1, 2], [2, 1, 3]] : [[1, 2, 3], [3, 2, 1]]
        [%(check "by #{f.name}", ids(browser.get("/#{plural}?sort=#{f.name}")), #{up}),
         %(check "by #{f.name}, reversed", ids(browser.get("/#{plural}?sort=-#{f.name}")), #{down})]
      end
      checks << %(check "an order that is not offered", browser.get("/#{plural}?sort=id%3BDROP").status, 422) unless @sorts.empty?
      checks
    end

    def page_checks(access)
      plural = access.plural
      filter = @filters.first
      asked = []
      asked << "#{filter.name}=#{filter.type == :boolean ? "true" : Road.query_component(filter.sample_create)}" if filter
      asked << "sort=-#{@sorts.first.name}" unless @sorts.empty?
      query = asked.join("&")
      link = access.html ? %(body.include?('href="?#{query.gsub("&", "&amp;")}&amp;page=2"')) : %(header("link") == '<?#{query}&page=2>; rel="next"')
      <<~RUBY
        26.times { add #{"1, " if access.owner?}first }
        listed = browser.get("/#{plural}?#{query}")
        check "a full page", ids(listed).length, 25
        check "the next page keeps the choice", listed.#{link}, true
        check "and has the rest", ids(browser.get("/#{plural}?#{query}&page=2")).length, #{filter ? 3 : 4}
      RUBY
    end
  end
end
