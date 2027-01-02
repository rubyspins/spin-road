# Opt-in controllers in the style of Rails, beside routes with blocks.
#
#   require "road/controllers"
#   require_relative "controllers/books_controller"   # before the routes that name it
#
#   class App < Road
#     resources :books, only: %i[index show] do
#       resources :reviews, only: :index              # /books/:book_id/reviews
#     end
#     get "/about", to: "pages#about"
#   end
#
# Both kinds of route share one router. A controller or an action that does not exist stops
# the app when it starts, not the first request. What is here behaves as in Rails; what is
# not says at start what to write instead.
require_relative "../road"
require_relative "controllers/names"
require_relative "controllers/json_value"
require_relative "controllers/controller"

class Road
  module Controllers
    # A route that cannot work, found when the app starts.
    class RouteError < ArgumentError; end

    # action => verb and path after the collection's. update answers PATCH and PUT.
    ACTIONS = {
      "index" => ["GET", ""], "create" => ["POST", ""], "new" => ["GET", "/new"], "edit" => ["GET", "/:id/edit"],
      "show" => ["GET", "/:id"], "update" => ["PATCH", "/:id"], "destroy" => ["DELETE", "/:id"]
    }.freeze

    # Each route's block and the endpoint it runs: for road routes, on CRuby.
    BLOCKS = {}.compare_by_identity

    def self.endpoint_of(block) = BLOCKS[block]

    # One action of one controller: what a route runs.
    class Endpoint
      attr_reader :controller, :action, :label, :path, :record_name

      def initialize(path, action)
        @path = path
        @label = "#{path}##{action}"
        @controller = Endpoint.find(path, @label)
        @action = action.to_sym
        @record_name = Names.singular(path.split("/").last.to_s)
        @controller.check_hooks
        @controller.check_rescues
      end

      # A public method that the app wrote: not Road::Controller's, nor Object's, such as display.
      def defined?
        return false unless @controller.public_method_defined?(@action)
        return true unless Controller.public_method_defined?(@action)

        klass = @controller
        klass = klass.superclass until klass == Controller || klass.public_method_defined?(@action, false)
        klass != Controller
      end

      # The route's block. An action's own value is not an answer, as in Rails.
      def to_proc
        endpoint = self
        block = proc do |*_values|
          endpoint.run
          nil
        end
        BLOCKS[block] = self unless RUBY_ENGINE == "spinel"
        block
      end

      def run = @controller.new.process(self)

      def self.find(path, label)
        name = Names.controller(path)
        unless path.match?(%r{\A[a-z][a-z0-9_]*(?:/[a-z][a-z0-9_]*)*\z})
          raise RouteError, "#{label.inspect} does not name an action: write it as \"books#index\""
        end
        unless Object.const_defined?(name)
          raise RouteError, "#{label} needs #{name}: add require_relative \"controllers/#{path}_controller\" above the app's class"
        end

        Object.const_get(name)
      end

      # "books#index"
      def self.parse(target)
        path, action, more = target.to_s.split("#", 3)
        raise RouteError, "to: #{target.inspect} does not name an action: write it as \"books#index\"" if action.to_s.empty? || more

        endpoint = new(path.to_s, action)
        return endpoint if endpoint.defined?

        raise RouteError, "#{endpoint.label} is missing: add a public method #{action} to #{endpoint.controller}"
      end
    end

    # The actions that only: and except: leave, in Rails' order.
    def self.chosen(only, except)
      raise RouteError, "resources takes only: or except:, not both" if only && except

      names = list(only || except)
      unknown = names - ACTIONS.keys
      unless unknown.empty?
        raise RouteError, "resources has no action #{unknown.join(", ")}: it knows #{ACTIONS.keys.join(", ")}. " \
                          "For another one, write get \"/books/:id/#{unknown.first}\", to: \"books##{unknown.first}\""
      end
      return ACTIONS.keys & names if only

      ACTIONS.keys - names
    end

    def self.list(value) = (value.is_a?(Array) ? value : [value]).compact.map(&:to_s)

    # The endpoints of one resources line. They are checked together, so that the message has
    # the whole line to write.
    def self.endpoints(name, path, actions)
      found = actions.map { |action| Endpoint.new(path, action) }
      missing = found.reject(&:defined?)
      return found if missing.empty?

      have = (found - missing).map { |endpoint| endpoint.action.to_s }
      fix = have.empty? ? "" : ", or write resources :#{name}, only: %i[#{have.join(" ")}]"
      raise RouteError, "#{found.first.controller} has no #{missing.map(&:action).join(", ")}: add public methods#{fix}"
    end
  end

  class << self
    # The verbs of road.rb, which also take to: "books#index" in place of a block.
    # rubocop:disable Naming/MethodParameterName -- as: and on: are the names in road.rb
    def get(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("GET", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    def post(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("POST", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    def put(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("PUT", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    def patch(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("PATCH", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    def delete(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("DELETE", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    def head(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("HEAD", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    def options(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("OPTIONS", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    def update(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      patch(pattern, to:, max_body:, as:, on:, &action)
      put(pattern, to:, max_body:, on:, &action)
    end
    # rubocop:enable Naming/MethodParameterName

    # The seven routes of Rails, or those that only: and except: leave. In the block, resources
    # are nested: their paths start with /books/:book_id.
    def resources(name, only: nil, except: nil, path: nil, controller: nil, &nested)
      base = "/#{(path || name).to_s.delete_prefix("/")}"
      actions = Controllers.chosen(only, except)
      endpoints = actions.empty? ? [] : Controllers.endpoints(name, (controller || name).to_s, actions)
      endpoints.each { |endpoint| resource_route(base, endpoint) }
      on("#{base}/:#{Controllers::Names.singular(name.to_s)}_id", &nested) if nested
      nil
    end

    # Rails' other ways to draw routes, each with the line that does it here.
    def resource(name, **) = refuse_route("resource :#{name}", "get \"/#{name}\", to: \"#{name}s#show\"")
    def root(*) = refuse_route("root", "get \"/\", to: \"pages#home\"")
    def member = refuse_route("member", "get \"/books/:id/preview\", to: \"books#preview\", outside resources")
    def collection = refuse_route("collection", "get \"/books/search\", to: \"books#search\", outside resources")
    def scope(*, **) = refuse_route("scope", "on \"/admin\" do ... end")

    def namespace(name, **) = refuse_route("namespace :#{name}", "on \"/#{name}\" do resources :books, controller: \"#{name}/books\" end")

    private

    # What the route runs: its block, or the action that to: names.
    def routed(pattern, target, block)
      return block if target.nil?
      raise Controllers::RouteError, "#{pattern.inspect} has both to: and a block: keep one" if block

      Controllers::Endpoint.parse(target).to_proc
    end

    def resource_route(base, endpoint)
      verb, rest = Controllers::ACTIONS[endpoint.action.to_s]
      pattern = scoped(base + rest)
      router.add(verb, pattern, endpoint.to_proc)
      router.add("PUT", pattern, endpoint.to_proc) if verb == "PATCH"
    end

    def refuse_route(what, line) = raise(Controllers::RouteError, "Road has no #{what}: write #{line}")
  end
end
