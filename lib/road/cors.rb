# frozen_string_literal: true

# Cross-origin resource sharing for Road apps, in place of rack-cors (which is Rack
# middleware and so not there natively).
#
#   require_relative "../lib/road/cors"
#
#   class Api < Road
#     cors origins: ENV.fetch("CORS_ORIGIN", "*").split(","), credentials: true
#   end
#
# A request with an Origin header that origins allows gets access-control-allow-origin
# (and vary: origin when the answer depends on it). A preflight (OPTIONS with
# Access-Control-Request-Method) from an allowed origin answers 204 at once with the
# allowed methods, headers and max age; from any other origin it goes on to the routes
# with no CORS headers, so the browser refuses it. "*" in origins allows any origin, and
# in headers allows whatever the preflight asks for; with credentials the origin is
# echoed instead of "*", as browsers require.
require_relative "../road"

class Road
  class Cors
    METHODS = %w[GET HEAD POST PUT PATCH DELETE OPTIONS].freeze

    def initialize(origins, methods, headers, expose, max_age, credentials)
      @any_origin = origins.include?("*")
      @origins = origins.map { |origin| Response.header_safe(origin.strip) }
      @methods = Response.header_safe(methods.map(&:upcase).join(", "))
      @any_header = headers.include?("*")
      @headers = Response.header_safe(headers.join(", "))
      @expose = Response.header_safe(expose.join(", "))
      @max_age = max_age ? max_age.to_s : nil
      @credentials = credentials
    end

    # Before the route: answers a preflight from an allowed origin with 204 and the
    # allowed methods, headers and max age. Anything else goes on to the routes.
    def preflight(req, res)
      return unless preflight?(req)

      origin = req.header("origin")
      return unless origin && allowed?(origin)

      res["access-control-allow-methods"] = @methods
      asked = req.header("access-control-request-headers")
      allow_headers = @any_header ? asked : @headers
      res["access-control-allow-headers"] = allow_headers if allow_headers && !allow_headers.empty?
      res["access-control-max-age"] = @max_age if @max_age
      raise Halt.new(204, nil)
    end

    # After the route, so it also covers halts, 404s and 500s (an error resets the
    # response): the origin the browser may show the answer to.
    def decorate(req, res)
      origin = req.header("origin")
      return unless origin && allowed?(origin)

      if @any_origin && !@credentials
        res["access-control-allow-origin"] = "*"
      else
        res["access-control-allow-origin"] = origin
        res["vary"] = res["vary"] ? "#{res["vary"]}, origin" : "origin"
      end
      res["access-control-allow-credentials"] = "true" if @credentials
      res["access-control-expose-headers"] = @expose unless @expose.empty? || preflight?(req)
    end

    def preflight?(req) = req.method == "OPTIONS" && !req.header("access-control-request-method").nil?

    def allowed?(origin) = @any_origin || @origins.include?(origin)
  end

  class << self
    # Turns on CORS for every route of this app: a before filter answers preflights, an
    # after filter adds the origin headers. Declare it first so it runs before the app's own.
    #   origins:     allowed Origin values, exact match; "*" allows any
    #   methods:     answered to a preflight
    #   headers:     request headers a preflight may ask for; "*" allows any
    #   expose:      response headers the page's script may read
    #   max_age:     seconds a browser may cache the preflight, or nil
    #   credentials: allow cookies and Authorization (echoes the origin, never "*")
    def cors(origins:, methods: Cors::METHODS, headers: ["*"], expose: [], max_age: 600, credentials: false)
      policy = Cors.new(origins, methods, headers, expose, max_age, credentials)
      before { policy.preflight(CURRENT.req, CURRENT.res) }
      after { policy.decorate(CURRENT.req, CURRENT.res) }
    end
  end
end
