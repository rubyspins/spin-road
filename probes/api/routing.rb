# on nesting, mount, HEAD from GET, relative and empty patterns, scoped filters.
require_relative "../../lib/road"
require_relative "support"

class AdminApp < Road
  before do
    halt 401, "admins only" unless header("x-user") == "ada"
  end

  get "/" do
    text "admin root"
  end

  get "/users/:id" do |id|
    text "admin user #{id}"
  end
end

class StatusApp < Road
  get "/up" do
    json "{\"ok\":true}"
  end
end

class NestApp < Road
  get "/" do
    text "home"
  end

  on "/posts" do
    get do
      text "post index"
    end

    post do
      status 201
      text "created"
    end

    get ":id" do |id|
      text "post #{id}"
    end

    on ":post_id/comments" do
      before do
        set_header "x-trace", "comments"
      end

      get do |post_id|
        text "comments of #{post_id}"
      end

      get "/:id" do |post_id, id|
        text "comment #{id} of #{post_id}"
      end
    end
  end

  on "/api/" do
    get "/" do
      text "api with trailing slash"
    end

    get "v1/*rest" do |rest|
      text "v1 #{rest}"
    end
  end

  mount "/admin", AdminApp
  mount "/", StatusApp

  head "/explicit-head" do
    set_header "x-trace", "explicit"
  end

  get "/explicit-head" do
    text "get body"
  end
end

show NestApp, "root", "GET", "/"
show NestApp, "on: empty pattern", "GET", "/posts"
show NestApp, "on: post", "POST", "/posts"
show NestApp, "on: relative", "GET", "/posts/7"
show NestApp, "on: 405", "DELETE", "/posts/7"
show NestApp, "nested on with capture", "GET", "/posts/7/comments"
show NestApp, "nested on, two captures", "GET", "/posts/7/comments/3"
show NestApp, "scoped filter does not leak", "GET", "/posts/7"
show NestApp, "on prefix with slash", "GET", "/api/"
show NestApp, "on prefix without slash", "GET", "/api"
show NestApp, "on splat", "GET", "/api/v1/a/b"
show NestApp, "capture filter misses shorter path", "GET", "/posts/7"
show NestApp, "capture filter misses empty segment", "GET", "/posts//comments"
show NestApp, "mount denied", "GET", "/admin"
show NestApp, "mount allowed", "GET", "/admin", "X-User: ada"
show NestApp, "mount capture", "GET", "/admin/users/9", "X-User: ada"
show NestApp, "mount filter scoped", "GET", "/posts", "X-User: bob"
show NestApp, "mount at root", "GET", "/up"
show NestApp, "HEAD from GET", "HEAD", "/posts/7"
show NestApp, "HEAD of 404", "HEAD", "/nope"
show NestApp, "HEAD explicit route", "HEAD", "/explicit-head"
show NestApp, "HEAD where only POST", "HEAD", "/posts/7/comments/3/x"
puts "join: #{Road.join("", "")} #{Road.join("", "x")} #{Road.join("/a", "")} #{Road.join("/a", ":id")} #{Road.join("/a", "/b")}"

class NoControllersApp < Road; end

begin
  NoControllersApp.get "/books", to: "books#index"
rescue ArgumentError => e
  puts "to: without road/controllers: #{e.message}"
end
