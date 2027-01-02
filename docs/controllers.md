# Controllers

Write routes as Rails-style controllers, beside routes with blocks or instead of them. Both share one router, and both run on Ruby
and natively.

```ruby
# app.rb
require "road"
require "road/controllers"
require_relative "controllers/application_controller"
require_relative "controllers/books_controller"

class App < Road
  resources :books, only: %i[index show create update destroy], param: "id(int)"
  get "/about", to: "pages#about"
  get("/up") { text "ok" }
end
```

```ruby
# controllers/books_controller.rb
class BooksController < ApplicationController
  before_action :set_book, only: %i[show update destroy]

  def show = render(json: @book)

  def create
    book = Book.new(book_params.to_h)
    return render json: { error: "invalid" }, status: :unprocessable_entity unless book.valid?

    book.save
    render json: book, status: :created
  end

  private

  def set_book
    @book = Book[params[:id]]
    head :not_found if @book.nil?
  end

  def book_params = params.expect(book: %i[title pages])
end
```

`ApplicationController` is yours: `class ApplicationController < Road::Controller`. To start with working code, run
`bundle exec road generate resource book title:string --controller`, with `--html` for pages and forms. `--access`, `--filter` and
`--sort` work too: [road generate resource](road-cli.md#road-generate-resource). [Recipes for controllers](recipes-controllers.md) has
code for JSON, transactions, access and CSV.

**What is here behaves as in Rails 8.1.** What is not stops the app when it starts, with the line to write instead. So do an action or a
hook that doesn't exist, and a misspelled `only:`.

## Routes

| Write | For |
| --- | --- |
| `resources :books` | The seven routes of Rails. `update` answers `PATCH` and `PUT` |
| `only:`, `except:`, `path:`, `controller:` | Fewer routes, another path, another controller |
| `param: :slug` | `/books/:slug` and `params[:slug]` |
| `param: "id(int)"` | Whole numbers only: `/books/x` is a 404, and `params[:id]` is an Integer |
| `resources :books do resources :reviews end` | `/books/:book_id/reviews` |
| `get "/search", to: "books#search"` | One action, with any verb |
| `on "/admin" do resources :books, controller: "admin/books" end` | `Admin::BooksController`, in place of `namespace` |

Every controller is required above the app's class. `road routes` shows the action of each route and the line of its method.

## Actions

- `render json:`, `render plain:`, `render html:` or `render :new`, with `status: :created` or a number, and `location:`.
- `head :no_content` and `redirect_to "/books"`. Another site needs `allow_other_host: true`.
- None of them ends the action, and a second answer raises: write `return render ...`.
- An action that doesn't answer renders its own template, or else a 204.
- `render json:` sends a record as its `to_api`, which generated models have. A class without one raises, so that no column is sent by
  accident.
- For everything else, call Road: `Road.session`, `Road.cookie("theme")`, `Road.halt`. They are in the [App API](road-api.md).

## Params

`params` has the path's, the query's and the body's values, by String or Symbol. A JSON body is in it too, with or without its root:
`{"title": "Dune"}` is also `params[:book]` in `BooksController`.

- `params.expect(book: [:title, { tags: [] }])` and `params.permit(:title)` pick what you name. `expect` answers 400 when something is
  missing or has another shape, and so does `params.require(:book)`.
- **Give a record `book_params.to_h`**, as above. Without `to_h` the native program crashes, although Ruby doesn't.
- A `:id(int)` in the path is an Integer, also in `get "/books/:id(int)", to: "books#show"` and as a nested `params[:book_id]`. This is
  Road's own addition. Other values from a path, a query or a form are Strings, and a model casts what it is given.
- On a clash the query wins over the body, as in Rails, and `Road.params` has it the other way round. Check and use a value from the
  same one.

## Hooks and errors

```ruby
class ApplicationController < Road::Controller
  before_action :require_login
  rescue_from KeyError, with: :bad_request

  private

  def require_login
    head :unauthorized if Road.session["account_id"].nil?
  end

  def bad_request(error) = render(json: { error: error.message }, status: 400)
end
```

- `before_action`, `after_action`, `skip_before_action` and `skip_after_action` take methods, `only:` and `except:`. A `before_action`
  that answers stops the action.
- Subclasses inherit hooks and `rescue_from`. Write a parent's in its class body: later ones are refused.
- Blocks and `around_action` are not supported. For the second, use the app's [`around`](routing.md#filters).
- **Don't name a hook like a method outside any class**, such as the `check` of a generated test. The native program would call that one.

## Views

A template that reads `@book` belongs to the controllers. `road views` puts these templates in `Views::Actions`:

```ruby
class ApplicationController < Road::Controller
  include Views::Actions
end
```

`views/books/show.erb` is then the answer of `books#show`, inside `views/layouts/application.erb` if there is one. `render :new` renders
another, and `layout: false` leaves the layout out. Partials take what they need: `<%== Views.books_row(book: book) %>`.

`Views::Actions` is there as soon as one template reads an instance variable.

## What it costs

On an M-series Mac, a route with a controller takes 1 to 3 microseconds more than one with a block, and the native program is 1 MB larger.
An app that doesn't require `road/controllers` pays nothing.
