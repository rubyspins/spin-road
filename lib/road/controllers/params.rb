require "json"
require_relative "../nested_params"

class Road
  class Request
    # [name, value] for each part of the path, in order.
    def path_pairs = @param_names ? @param_names.zip(@param_values) : []
  end

  # A controller's params, as in Rails: the path's, the query's, and a form's or a JSON body's,
  # by String or Symbol. They must be permitted before a record takes them.
  #
  #   Book.create(params.expect(book: %i[title pages]))
  class Params
    SCALARS = [String, Integer, Float, TrueClass, FalseClass, NilClass, Upload].freeze

    # A parameter is not there, or is not what expect asks for: a 400.
    class Missing < KeyError
      attr_reader :param

      def initialize(param)
        @param = param.to_s
        super("param is missing or the value is empty or invalid: #{param}")
      end
    end

    # A record was given params that nobody permitted.
    class Unpermitted < ArgumentError
      def message = "these params are not permitted yet: write params.permit(:title) or params.expect(book: [:title])"
    end

    # The body could not be read: a 400.
    class Malformed < ArgumentError; end

    # The params of a request. name is what Rails calls the root of a JSON body that has none:
    # {"title": "x"} is also params[:book] in BooksController. path_values are what the route's
    # block received: in the path's order, with nil for an optional part that is not there.
    def self.from(req, name, path_values)
      values = body_values(req, name)
      NestedParams.parse(req.query_string).each { |key, value| values[key] = value }
      typed = path_values.compact # says which are Integers; what a name holds is always the request's own
      req.path_pairs.each_with_index { |(key, value), i| values[key] = typed[i].is_a?(Integer) ? value.to_i : value }
      new(values, false)
    rescue NestedParams::Invalid => e
      raise Malformed, e.message
    end

    def self.body_values(req, name)
      if req.multipart?
        values = NestedParams.parse(req.form.map { |key, value| "#{Road.query_component(key)}=#{Road.query_component(value)}" }.join("&"))
        raise Malformed, "too many uploads" if req.uploads.size > NestedParams::MAX_FIELDS

        req.uploads.each { |key, file| NestedParams.assign(values, NestedParams.path(key), file) }
        values
      elsif req.form? then NestedParams.parse(req.body)
      elsif req.header("content-type").to_s.downcase.match?(%r{\Aapplication/(?:[a-z0-9.+-]+\+)?json\b}) then json_values(req.body, name)
      else {}
      end
    end

    def self.json_values(body, name)
      return {} if body.strip.empty?

      parsed = JSON.parse(body)
      return { "_json" => parsed } unless parsed.is_a?(Hash)

      values = parsed.dup
      values[name] = parsed unless parsed.key?(name)
      values
    rescue JSON::ParserError
      raise Malformed, "the body is not JSON"
    end

    def initialize(values, permitted)
      @values = values
      @permitted = permitted
    end

    def [](name) = wrap(@values[name.to_s])
    def key?(name) = @values.key?(name.to_s)
    def keys = @values.keys
    def empty? = @values.empty?
    def permitted? = @permitted

    def fetch(name, default = NOTHING)
      return self[name] if key?(name)
      raise Missing, name if default.equal?(NOTHING)

      default
    end

    def dig(name, *rest)
      value = self[name]
      return value if rest.empty? || value.nil?

      value.dig(*rest)
    end

    # The value, which must not be empty; false is fine. An Array of names gives all of them.
    def require(name)
      return name.map { |one| self.require(one) } if name.is_a?(Array)

      value = self[name]
      raise Missing, name if value.nil? || (value != false && blank?(value))

      value
    end

    # Only what the filters name: :title for one value, tags: [] for a list of them,
    # book: [:title] for what is inside, and book: {} for anything inside.
    def permit(*filters, **nested)
      kept = {}
      filters.flatten.each do |filter|
        if filter.is_a?(Hash) then filter.each { |name, inner| keep(kept, name.to_s, inner, nil) }
        else keep_scalar(kept, filter.to_s)
        end
      end
      nested.each { |name, inner| keep(kept, name.to_s, inner, nil) }
      Params.new(kept, true)
    end

    # permit and require in one: a 400 when something is missing or has another shape. A list of
    # records is authors: [[:name]].
    def expect(*names, **nested)
      found = names.map { |name| expected(name.to_s, nil) }
      nested.each { |name, inner| found << expected(name.to_s, inner) }
      found.length == 1 ? found[0] : found
    end

    def permit! = Params.new(@values, true)

    # For a record: Book.new(params.permit(:title)) reads them with each.
    def each(&) = permitted_values.each(&)
    def to_h = permitted_values.dup
    def to_api = to_h
    def merge(other) = Params.new(@values.merge(other.to_h.transform_keys(&:to_s)), @permitted)
    def except(*names) = Params.new(@values.except(*names.map(&:to_s)), @permitted)
    def slice(*names) = Params.new(@values.slice(*names.map(&:to_s)), @permitted)

    private

    def permitted_values = @permitted ? @values : raise(Unpermitted)
    def scalar?(value) = SCALARS.any? { |type| value.is_a?(type) }

    def wrap(value)
      return Params.new(value, @permitted) if value.is_a?(Hash)
      return value.map { |item| wrap(item) } if value.is_a?(Array)

      value
    end

    def blank?(value)
      return value.strip.empty? if value.is_a?(String)

      (value.is_a?(Params) || value.is_a?(Array)) && value.empty?
    end

    def keep_scalar(kept, name)
      value = @values[name]
      kept[name] = value if @values.key?(name) && scalar?(value)
    end

    def keep(kept, name, inner, list)
      value = @values[name]
      found = if inner.is_a?(Array) && inner.empty? then scalars(value)
              elsif value.is_a?(Hash) then list ? nil : inside(value, inner)
              elsif value.is_a?(Array) then records(value, inner, list)
              end
      kept[name] = found unless found.nil?
    end

    def scalars(value) = value.is_a?(Array) && value.all? { |item| scalar?(item) } ? value : nil

    # list: whether the value must be a list (true), must not be (false) or may be (nil).
    def records(value, inner, list) = list == false ? nil : value.grep(Hash).map { |item| inside(item, inner) }

    def inside(value, inner)
      return value if inner.is_a?(Hash) && inner.empty?

      Params.new(value, false).permit(*(inner.is_a?(Array) ? inner : [inner])).to_h
    end

    def expected(name, inner)
      kept = {}
      if inner.nil? then keep_scalar(kept, name)
      else
        list = inner.is_a?(Array) && inner.length == 1 && inner[0].is_a?(Array)
        keep(kept, name, list ? inner[0] : inner, list)
      end
      Params.new(kept, true).require(name)
    end
  end
end
