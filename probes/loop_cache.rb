# Server under test for probes/loop_cache_check.rb: pages answered from the event loop.
#
# cached_get runs before the router, so the lookup verifies access itself. This app keeps
# a room page per member and lets the check revoke membership, sign a reader out and
# change the data version, so the check can prove the loop never serves a page the
# normal dispatch would refuse. It runs both with and without a thread pool.
require_relative "../lib/road"
require_relative "../lib/road/session"
require_relative "../lib/road/server"
require_relative "../lib/road/page_cache"
require_relative "../lib/road/threads" if ENV.fetch("THREADS", "0").to_i > 0

SECRET = "0123456789abcdef0123456789abcdef-loop-cache-probe"

# Membership and sign-ins, as a database would hold them. The data version changes
# whenever either changes, which is what empties the page cache.
module Members
  @version = 1
  @rooms = { "alice" => [1, 2], "bob" => [1] }
  @signed_in = { "alice" => true, "bob" => true }
  @loop_hits = 0

  class << self
    attr_reader :version
    attr_accessor :loop_hits

    def version_of = @version

    def member?(who, room) = @signed_in[who] && (@rooms[who] || []).include?(room)

    def remove(who, room)
      (@rooms[who] || []).delete(room)
      @version += 1
    end

    def sign_out(who)
      @signed_in[who] = false
      @version += 1
    end
  end
end

class LoopApp < Road
  PAGE_VARY = %w[turbo-frame].freeze

  sessions secret: SECRET
  page_cache(megabytes: 4) { Members.version_of }

  class << self
    # The cookie says who, as a signed session would.
    def who = cookie("who").to_s

    def room_page(room)
      html "<!doctype html><title>Room #{room}</title><p>room #{room} v#{Members.version_of}</p>" +
           ("<i>filler</i>" * 100)
    end
  end

  get "/rooms/:id(int)" do |id|
    not_found! unless Members.member?(who, id)
    cached_page(etag: true, vary: PAGE_VARY) { room_page(id) }
  end

  # No etag: true, like a sidebar. A conditional request must leave the loop.
  get "/sidebar" do
    not_found! if who.empty?
    cached_page(vary: PAGE_VARY) { html "<!doctype html><p>sidebar v#{Members.version_of}</p>" }
  end

  # Its lookup raises, so the route has to answer.
  get("/broken") { text "from the route" }

  # Never loop-served: it sets a cookie, so the page cache refuses to keep it.
  get "/rooms/:id(int)/visit" do |id|
    not_found! unless Members.member?(who, id)
    set_cookie "last", id.to_s
    cached_page(vary: PAGE_VARY) { room_page(id) }
  end

  # Never loop-served: showing a flash changes the session.
  get "/flash" do
    cached_page do
      session.delete("alert")
      html "<!doctype html><p>flash</p>"
    end
  end

  get("/alert") do
    session["alert"] = "saved"
    text "ok"
  end
  get("/loop-hits") { text Members.loop_hits.to_s }
  get("/sign-out/:who") do |who|
    Members.sign_out(who)
    text "ok"
  end
  get("/remove/:who/:room(int)") do |who, room|
    Members.remove(who, room.to_i)
    text "ok"
  end
end

server = Road::Server.from_env(LoopApp.handler)

# A wider prefix registered first, which declines everything but /rooms/wide. The
# narrower /rooms/ lookup below must still run for every other room page.
server.cached_get("/broken") { |_request, _response| raise ArgumentError, "lookup bug" }
server.cached_get("/rooms") do |request, response|
  next false unless request.path == "/rooms/wide"

  response.text "wide"
  true
end

# A page kept without an ETag: the loop serves it, but never answers a conditional
# request for it, because it has no validator to compare against.
server.cached_get("/sidebar") do |request, response|
  next false if request.cookie("who").to_s.empty?

  hit = LoopApp.router.page_cache.serve_cached(request, response, vary: LoopApp::PAGE_VARY)
  Members.loop_hits += 1 if hit
  hit
end

# The loop's own lookup: it checks the cookie and membership against one version read,
# then asks the page cache for the page the route would have rendered.
server.cached_get("/rooms/") do |request, response|
  id = request.path.delete_prefix("/rooms/")
  next false unless id.match?(/\A[0-9]+\z/)

  next false unless Members.member?(request.cookie("who").to_s, id.to_i)

  hit = LoopApp.router.page_cache.serve_cached(request, response, vary: LoopApp::PAGE_VARY)
  Members.loop_hits += 1 if hit
  hit
end

server.run
