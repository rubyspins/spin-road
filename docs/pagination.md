# Lists in pages

A list that starts with ten rows can grow to ten thousand. This guide shows two ways to cut it into pages: numbered
pages, which suit most lists, and "older than this one", which stays fast however long the list gets.

Spinoff reads the rows. `road/pagination` reads the page number from the address and writes the links.

## Numbered pages

Suppose your app has a `Book` model. Ask for one page of it:

```ruby
require "road/pagination"
require "spinoff/model"

class App < Road
  get "/books" do
    page = Book.order(:title).page(page_number, per: 25)
    html Views.layout(title: "Books") {
      Views.books_index(books: page.rows, previous_href: page_href(page.previous_page), next_href: page_href(page.next_page))
    }
  end
end
```

`page_number` is the number in `/books?page=2`. People and bots will also send `page=0`, `page=-1` and `page=hello`; those
all mean page 1, so your route needs no checks. A number past the end gives an empty page with a link back.

`page_href` makes the link to another page. It keeps the rest of the address, so a search stays a search:
on `/books?q=ruby&page=2` the next link is `?q=ruby&page=3`. Without a next page, it gives `nil`.

The page itself is yours to write. In `views/books/index.erb`:

```erb
<%# locals: (books:, previous_href:, next_href:) %>
<h1>Books</h1>
<ul>
<% books.each do |book| %>
  <li><%= book.title %></li>
<% end %>
</ul>
<% if previous_href || next_href %>
<nav aria-label="Pages">
  <% if previous_href %><a href="<%= previous_href %>" rel="prev">Previous</a><% end %>
  <% if next_href %><a href="<%= next_href %>" rel="next">Next</a><% end %>
</nav>
<% end %>
```

Run `road views` afterwards. `road generate resource book title:string --html` writes all of this for you.

### Page 2 of 14

To show how many pages there are, use `page.number` and `page.last_page`, or `page.total` for the number of rows. The
database counts the rows only when you ask, so leave them out where nobody needs them. On a big table the count can
take longer than the page.

### In an API

Send the rows as usual and let `link_pages` say where the other pages are:

```ruby
get "/api/books" do
  page = Book.order(:id).page(page_number, per: 25)
  link_pages page
  page.rows.map { |book| {id: book.id, title: book.title} }
end
```

The answer to `/api/books?page=2` then has this header, which many API clients can follow by themselves:

```
Link: <?page=3>; rel="next", <?>; rel="prev"
```

The links are relative to the address that was asked for. `<?>` is the first page.

## Filters and order

Name the fields that people may narrow and order a list by, and Road writes the rest:

```sh
bundle exec road generate resource book title:string year:integer published:boolean --filter published,year --sort title,year
```

`/books?published=true&sort=-title` now shows the published books, from Z to A. The `-` turns the order around. Books with the
same title are ordered by their id, so none is skipped or shown twice between pages. The links to other pages keep the
filters. With `--html` the page gets a form for them, which starts again from page 1.

The code is `Book.list` in `models/book.rb`, yours to change. It takes rows and returns fewer of them, so with
`--access owner` people still see only their own.

- Only the fields you named reach the database. Another order, or a year that is not a number, gets a 422 that says what
  is possible. Parameters the list doesn't know are ignored.
- A filter finds exact matches, in `string`, `integer`, `boolean` and `date` fields. An empty one counts as not asked for.
- You can order by every type but `text` and `json`. The migration adds an index for each order and filter.

## Long lists

Numbered pages have two weak spots. To show page 1,000, the database reads the 999 pages before it and throws them away. And
when someone adds a row while you read page 1, the last row you saw comes back at the top of page 2.

A feed, a chat or a log does better with "what comes after the last row I have":

```ruby
get "/feed" do
  posts = Post.order(created_at: :desc, id: :desc)
  last = Post[query["after"].to_i]
  posts = posts.after(last) if last

  shown = posts.limit(26).all # one more than we show tells us whether there are more
  more = shown.length > 25
  shown = shown.first(25)
  older_href = more ? query_with("after", shown.last.id) : nil

  html Views.layout(title: "Feed") { Views.feed(posts: shown, older_href: older_href) }
end
```

`query_with` replaces one parameter in the address and keeps the others, as `page_href` does.

Three things keep this correct and fast:

- **End the order with the id.** Two posts can share a time. Without the id, one of them may be skipped.
- **Add an index on the same columns:** `schema.add_index(:posts, [:created_at, :id])`.
- **Decide what a deleted post means.** Here, if the `after` post is gone, the reader starts again from the top. If
  that matters, put the time and the id in the link instead, and call `posts.after(time, id)`.

If the list depends on who is signed in, check that person's access to the `after` row too, as you would on its own page.

There are no page numbers and no "last page" this way. When people need to jump to page 7, use numbered pages.

## Coming from Rails

| In Rails | Here |
| --- | --- |
| kaminari: `Book.page(params[:page]).per(25)` | `Book.order(:id).page(page_number, per: 25)` |
| will_paginate: `Book.paginate(page: params[:page], per_page: 25)` | the same |
| pagy: `pagy(Book.all)` | the same; `page` holds both the numbers and the rows |
| `paginate @books`, `will_paginate @books`, `pagy_nav(@pagy)` | the `<nav>` above, in a template of your own |
| `@books.total_count`, `@books.total_pages` | `page.total`, `page.last_page` |

More about `page` and `after` is in [Spinoff's guide to queries](https://github.com/rubyspins/spinoff/blob/main/docs/queries.md#lists-in-pages).
