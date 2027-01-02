# The routes of docs/recipes.md. probes/tools/agent_guide.rb checks that the page shows this code.
require_relative "../fixtures/recipes/library"

class LibraryApp < Road
  sessions secret: "0123456789abcdef" * 4

  post "/sign-in/:id(int)" do |id|
    session["reader_id"] = id.to_s
    status 204
  end

  post "/lists" do
    id = Library.db.transaction do
      list_id = Library.db[:lists].insert(name: json_body["name"].to_s)
      Library.db[:list_readers].insert(list_id:, reader_id: Lists.reader_id)
      list_id
    end
    status 201
    { id: }
  end

  get "/lists/:list_id(int)/readers" do |list_id|
    Lists.find(list_id)
    { readers: Lists.readers(list_id).join(:readers, id: :reader_id).order(readers: :id).select(readers: %i[id name]).all }
  end

  # recipe: lists
  before "/lists" do
    halt 401, { error: "sign_in" } if Lists.reader_id.nil?
  end

  get "/lists" do
    { lists: Lists.mine.order(:name, :id).all }
  end

  on "/lists/:list_id(int)/readers" do
    put ":id(int)" do |list_id, id|
      Lists.find(list_id)
      Library.db[:list_readers].insert_conflict.insert(list_id:, reader_id: id) # nil when already there
      status 204
    rescue Spinoff::ForeignKeyConstraintViolation
      halt 404, { error: "not_found" }
    end

    delete ":id(int)" do |list_id, id|
      Library.db.transaction(immediate: true) do
        Lists.find(list_id)
        halt 404, { error: "not_found" } if Lists.readers(list_id).where(reader_id: id).empty?
        halt 409, { error: "last_reader" } if Lists.readers(list_id).count == 1
        Lists.readers(list_id).where(reader_id: id).delete
      end
      status 204
    end
  end
  # end

  # recipe: routes
  on "/authors/:author_id(int)/books" do
    get do |author_id|
      books = Books.table.where(author_id:).order(:title, :id)
      books = books.where(Spinoff[:copies] > 0) if params["available"] == "1"
      { books: books.all.map { |row| Books.json(row) } }
    end

    post do |author_id|
      input = json_body
      halt 422, { error: "invalid" } unless input.is_a?(Hash)
      title = input["title"].is_a?(String) ? input["title"].strip : ""
      copies = input.fetch("copies", 0)
      fields = Books.errors(title, copies)
      halt 422, { error: "invalid", fields: } unless fields.empty?
      halt 404, { error: "not_found" } if Library.db[:authors].where(id: author_id).empty?
      id = Books.table.insert(author_id:, title:, copies:, shelf_id: 1)
      status 201
      { id:, title:, copies: }
    rescue Spinoff::UniqueConstraintViolation
      halt 409, { error: "title_taken" }
    end
  end

  delete "/books/:id(int)" do |id|
    halt 404, { error: "not_found" } if Books.table.where(id:).delete == 0
    status 204
  end
  # end

  # recipe: transaction
  post "/books/:id(int)/loans" do |id|
    left = Library.db.transaction(immediate: true) do
      book = Books.table.where(id:).first
      halt 404, { error: "not_found" } if book.nil?
      halt 409, { error: "none_left" } if book["copies"] == 0
      Books.table.where(id:).update(copies: Spinoff[:copies] - 1)
      book["copies"] - 1
    end
    status 201
    { left: }
  end
  # end

  # recipe: csv in
  post "/authors/:author_id(int)/import", max_body: 1024 * 1024 do |author_id|
    text = body.dup.force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF")
    halt 422, { error: "unreadable" } unless text.valid_encoding?
    rows = CSV.parse(text) # every cell is a String, or nil when empty
    title_at = rows.empty? ? nil : rows[0].index("title")
    halt 422, { error: "unreadable" } if title_at.nil?
    titles = rows.drop(1).map { |row| row[title_at].to_s.strip }
    Library.db.transaction(immediate: true) do
      titles.each { |title| Books.table.insert(author_id:, title:, shelf_id: 1) }
    end
    status 201
    { imported: titles.size }
  rescue CSV::MalformedCSVError
    halt 422, { error: "unreadable" }
  rescue Spinoff::UniqueConstraintViolation
    halt 409, { error: "title_taken" }
  end
  # end

  # recipe: csv out
  get "/books.csv" do
    content_type "text/csv; charset=utf-8"
    set_header "content-disposition", 'attachment; filename="books.csv"'
    rows = Library.db[:books].join(:authors, id: :author_id)
      .order(books: :id).select(books: %i[title copies], authors: { name: :author }).all
    out = CSV.generate_line(%w[title author copies])
    rows.each { |row| out << CSV.generate_line([row["title"], row["author"], row["copies"]]) }
    res.write out
  end
  # end
end

require_relative "../fixtures/recipes/requests"
