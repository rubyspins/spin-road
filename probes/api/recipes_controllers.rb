# The routes of docs/recipes-controllers.md, with the requests of probes/api/recipes.rb.
# probes/tools/agent_guide.rb checks that the page shows this code.
require_relative "../fixtures/recipes/library"
require_relative "../../lib/road/controllers"

# recipe: application controller
class ApplicationController < Road::Controller
  private

  def not_found = render(json: { error: "not_found" }, status: :not_found)
end
# end

# recipe: books
class BooksController < ApplicationController
  rescue_from Spinoff::UniqueConstraintViolation, with: :title_taken

  def index
    books = Books.table.where(author_id: params[:author_id]).order(:title, :id)
    books = books.where(Spinoff[:copies] > 0) if params[:available] == "1"
    render json: { books: books.all.map { |row| Books.json(row) } }
  end

  def create
    title = params[:title].is_a?(String) ? params[:title].strip : ""
    copies = params.fetch(:copies, 0)
    fields = Books.errors(title, copies)
    return render json: { error: "invalid", fields: }, status: :unprocessable_entity unless fields.empty?

    author_id = params[:author_id]
    return not_found if Library.db[:authors].where(id: author_id).empty?

    id = Books.table.insert(author_id:, title:, copies:, shelf_id: 1)
    render json: { id:, title:, copies: }, status: :created
  end

  def destroy
    return not_found if Books.table.where(id: params[:id]).delete == 0

    head :no_content
  end

  private

  def title_taken(_error) = render(json: { error: "title_taken" }, status: :conflict)
end
# end

# recipe: transaction
class LoansController < ApplicationController
  def create
    id = params[:book_id]
    left = Library.db.transaction(immediate: true) do
      book = Books.table.where(id:).first
      Road.halt 404, { error: "not_found" } if book.nil?
      Road.halt 409, { error: "none_left" } if book["copies"] == 0
      Books.table.where(id:).update(copies: Spinoff[:copies] - 1)
      book["copies"] - 1
    end
    render json: { left: }, status: :created
  end
end
# end

# recipe: lists
class ListsController < ApplicationController
  before_action :require_reader

  def index = render(json: { lists: Lists.mine.order(:name, :id).all })

  private

  def require_reader
    render json: { error: "sign_in" }, status: :unauthorized if Lists.reader_id.nil?
  end
end

# Under ListsController, so that it asks for a reader too.
class ListReadersController < ListsController
  before_action :set_list
  rescue_from Spinoff::ForeignKeyConstraintViolation, with: :no_such_reader

  def update
    Library.db[:list_readers].insert_conflict.insert(list_id: @list["id"], reader_id: params[:id]) # nil when already there
    head :no_content
  end

  def destroy
    Library.db.transaction(immediate: true) do
      readers = Lists.readers(@list["id"])
      Road.halt 404, { error: "not_found" } if readers.where(reader_id: params[:id]).empty?
      Road.halt 409, { error: "last_reader" } if readers.count == 1
      readers.where(reader_id: params[:id]).delete
    end
    head :no_content
  end

  private

  def set_list = @list = Lists.find(params[:list_id])

  def no_such_reader(_error) = not_found
end
# end

# not on the page
class ListsController
  def create
    id = Library.db.transaction do
      list_id = Library.db[:lists].insert(name: params[:name].to_s)
      Library.db[:list_readers].insert(list_id:, reader_id: Lists.reader_id)
      list_id
    end
    render json: { id: }, status: :created
  end
end

class ListReadersController
  def index
    readers = Lists.readers(@list["id"]).join(:readers, id: :reader_id)
    render json: { readers: readers.order(readers: :id).select(readers: %i[id name]).all }
  end
end

# recipe: csv
class BookFilesController < ApplicationController
  def import
    titles = titles_in(Road.body)
    return unreadable if titles.nil?

    Library.db.transaction(immediate: true) do
      titles.each { |title| Books.table.insert(author_id: params[:author_id], title:, shelf_id: 1) }
    end
    render json: { imported: titles.size }, status: :created
  rescue CSV::MalformedCSVError
    unreadable
  rescue Spinoff::UniqueConstraintViolation
    render json: { error: "title_taken" }, status: :conflict
  end

  def export
    Road.content_type "text/csv; charset=utf-8"
    Road.set_header "content-disposition", 'attachment; filename="books.csv"'
    rows = Library.db[:books].join(:authors, id: :author_id)
      .order(books: :id).select(books: %i[title copies], authors: { name: :author }).all
    out = CSV.generate_line(%w[title author copies])
    rows.each { |row| out << CSV.generate_line([row["title"], row["author"], row["copies"]]) }
    response.write out
  end

  private

  # Every cell is a String, or nil when empty.
  def titles_in(body)
    text = body.dup.force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF")
    rows = text.valid_encoding? ? CSV.parse(text) : []
    title_at = rows.empty? ? nil : rows[0].index("title")
    rows.drop(1).map { |row| row[title_at].to_s.strip } if title_at
  end

  def unreadable = render(json: { error: "unreadable" }, status: :unprocessable_entity)
end
# end

class LibraryApp < Road
  sessions secret: "0123456789abcdef" * 4

  post "/sign-in/:id(int)" do |id|
    session["reader_id"] = id.to_s
    status 204
  end

  # recipe: routes
  on "/authors/:author_id(int)" do
    resources :books, only: %i[index create]
    post "/import", to: "book_files#import", max_body: 1024 * 1024
  end
  resources :books, only: :destroy, param: "id(int)" do
    resources :loans, only: :create
  end
  resources :lists, only: :index, param: "id(int)" do
    resources :readers, only: %i[update destroy], controller: "list_readers", param: "id(int)"
  end
  get "/books.csv", to: "book_files#export"
  # end

  post "/lists", to: "lists#create"
  get "/lists/:list_id(int)/readers", to: "list_readers#index"
end

require_relative "../fixtures/recipes/requests"
