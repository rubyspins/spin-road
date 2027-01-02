# Views that read a controller's instance variables: the action's own template, render :new,
# another controller's template, the layout, and a template that is missing.
require_relative "../../lib/road"
require_relative "../../lib/road/controllers"
require_relative "../api/support"
require_relative "views"
$stdout.sync = true # the warnings of a 500 stay in their place

class ApplicationController < Road::Controller
  include Views::Actions
end

class BooksController < ApplicationController
  def index = @books = ["Dune", "<Emma>"]

  def show
    @title = "One & only"
    @book = "Book #{params[:id]}"
  end

  def new = nil
  def create = render(:new, status: :unprocessable_entity)
  def bare = render("books/new", layout: false)
  def made = Road.status(201)
  def lost = render(:edit)
end

class ShelvesController < ApplicationController
  def index
    @books = ["Ulysses"]
    render "books/index"
  end
end

class App < Road
  resources :books, only: %i[index show new create]
  resources :shelves, only: :index
  get "/bare", to: "books#bare"
  get "/made", to: "books#made"
  get "/lost", to: "books#lost"
end

show App, "index", "GET", "/books"
show App, "show", "GET", "/books/7?page=%3C2%3E"
show App, "new", "GET", "/books/new"
show App, "create", "POST", "/books"
show App, "another controller's", "GET", "/shelves"
show App, "bare", "GET", "/bare"
show App, "no template of its own", "GET", "/made"
show App, "missing", "GET", "/lost"
