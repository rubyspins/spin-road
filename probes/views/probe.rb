# Precompiled ERB views (bin/road-views): views.rb is generated from views/*.erb, and
# the output must match on both runtimes. bin/probe also checks views.rb is current.
require_relative "../../lib/road"
require_relative "views"

class Item
  attr_reader :name, :price

  def initialize(name, price)
    @name = name
    @price = price
  end
end

class ViewsApp < Road
  ITEMS = [Item.new("tea", 3), Item.new("<script>", 4), Item.new("café & co", 5)].freeze

  get "/" do
    html Views.layout(title: "Items & more") { Views.index(items: ITEMS, notice: "Saved \"x\"") }
  end

  get "/empty" do
    html Views.layout(title: "Empty", lang: "uk") { Views.index(items: []) }
  end
end

def body_of(target)
  raw = ViewsApp.serve("GET", target, "", "", "", +"")
  raw[raw.index("\r\n\r\n") + 4..]
end

puts body_of("/")
puts "---"
puts body_of("/empty")
puts "---"
puts Views.plain
puts Views.items_row(item: Item.new("solo", 1))
puts "---"
puts Views.modifiers(admin: true, name: "<Aki>")
puts Views.modifiers(admin: false, name: "")
puts "---"
puts Views.blocks(names: ["Aki", "<Hanako>"])
puts Views.framed(title: "Frame") { Views.plain }
