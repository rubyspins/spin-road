# Controllers' routes: resources with only:, except: and nesting, to: "books#index", beside
# routes with blocks, mounted, and what stops an app when it starts.
require_relative "../../lib/road"
require_relative "../../lib/road/controllers"
require_relative "../../lib/road/optional_routes"
require_relative "support"

class RoutesController < Road::Controller
  private

  def say(what) = Road.text("#{self.class} #{what} #{params.keys.sort.map { |key| "#{key}=#{params[key]}" }.join(",")}")
end

class BooksController < RoutesController
  def index = say("index")
  def create = say("create")
  def new = say("new")
  def edit = say("edit")
  def show = say("show")
  def update = say("update")
  def destroy = say("destroy")
  def search = say("search")
  def quiet = { "not" => "an answer" }
end

class ReviewsController < RoutesController
  def index = say("index")
  def show = say("show")
  def helper = hidden

  private

  def hidden = say("hidden")
end

module Admin
  class OrderItemsController < RoutesController
    def index = say("index")
  end
end

class TypesController < Road::Controller
  def show = render(json: params.keys.to_h { |key| [key, "#{params[key].inspect} #{params[key].class}"] })
end

class YearsApp < Road
  get "/years/:year(int)", to: "types#show"
  get "/same/:id", to: "types#show"
  get "/log(/:year(int))(/by/:name)", to: "types#show"
end

class TypedApp < Road
  resources :types, only: :show, param: "id(int)" do
    resources :notes, only: :show, controller: "types", param: :slug
  end
  get "/archive/:name(/:year(int))", to: "types#show"
  mount "/shops/:id(int)", YearsApp
end

class ApiApp < Road
  resources :reviews, only: :index
end

class ControllersApp < Road
  get("/hello/:name") { |name| text "Hello #{name}" }
  get "/search", to: "books#search"
  get "/quiet", to: "books#quiet"
  resources :books do
    resources :reviews, only: %i[index show]
  end
  resources :people, only: [], controller: "books" do
    resources :reviews, except: %i[new create edit update destroy show], path: "notes"
  end
  on "/admin" do
    resources :order_items, only: "index", controller: "admin/order_items"
  end
  mount "/api", ApiApp
end

[
  %w[GET /hello/Ada], %w[GET /search?q=tea], %w[GET /quiet], %w[GET /books], %w[POST /books], %w[GET /books/new], %w[GET /books/7/edit],
  %w[GET /books/7], %w[PATCH /books/7], %w[PUT /books/7], %w[DELETE /books/7], %w[HEAD /books/7], %w[POST /books/7],
  %w[GET /books/7/reviews], %w[GET /books/7/reviews/2], %w[DELETE /books/7/reviews/2], %w[GET /people/3/notes],
  %w[GET /people], %w[GET /admin/order_items], %w[GET /api/reviews], %w[GET /reviews]
].each { |method, target| show ControllersApp, "#{method} #{target}", method, target }

# :id(int) is an Integer in params too, and nothing else answers to it.
%w[/types/7 /types/x /types/7?id=8&page=2 /types/7/notes/a-b /archive/a /archive/a/2026 /shops/3/years/2026 /shops/3/same/x
   /shops/3/log /shops/3/log/2026 /shops/3/log/by/ada?year=1 /shops/3/log/2026/by/ada].each do |target|
  show TypedApp, target, "GET", target
end

words = %w[books reviews order_items people boxes addresses categories statuses series movies heroes news staff]
puts words.map { |word| Road::Controllers::Names.singular(word) }.join(" ")

def refused(label)
  yield
  puts "#{label}: accepted"
rescue ArgumentError => e
  puts "#{label}: #{e.message}"
end

class Refused < Road; end

refused("no controller") { Refused.resources :cats }
refused("missing actions") { Refused.resources :reviews }
refused("none of them") { Refused.resources :reviews, only: :destroy }
refused("unknown action") { Refused.resources :books, only: %i[index serach] }
refused("only and except") { Refused.resources :books, only: :index, except: :show }
refused("shallow:") { Refused.resources :books, shallow: true }
refused("param:") { Refused.resources :books, param: "id(float)" }
refused("to: a missing action") { Refused.get "/x", to: "books#nope" }
refused("to: a private method") { Refused.get "/x", to: "reviews#hidden" }
refused("to: a method of Road::Controller") { Refused.get "/x", to: "books#process" }
refused("to: a method of Object") { Refused.get "/x", to: "books#display" }
refused("to: no action") { Refused.get "/x", to: "books" }
refused("to: a class name") { Refused.get "/x", to: "Books#index" }
refused("to: and a block") { Refused.get("/x", to: "books#index") { nil } }
refused("resource") { Refused.resource :profile }
refused("root") { Refused.root to: "books#index" }
refused("namespace") { Refused.namespace(:admin) { nil } }
refused("member") { Refused.member { nil } }
puts "routes of Refused: #{Refused.router.table.length}"
