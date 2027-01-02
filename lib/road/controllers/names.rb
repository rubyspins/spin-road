class Road
  module Controllers
    # The names Rails makes from "books": BooksController, and "book" for :book_id.
    module Names
      UNCOUNTABLE = %w[equipment information rice money species series fish sheep jeans police].freeze
      IRREGULAR = { "people" => "person", "men" => "man", "children" => "child", "sexes" => "sex", "moves" => "move",
                    "zombies" => "zombie" }.freeze

      # Rails' own rules, the first match first.
      SINGULAR = [
        [/database\z/, "database"], [/databases\z/, "database"], [/quizzes\z/, "quiz"], [/matrices\z/, "matrix"],
        [/vertices\z/, "vertex"], [/indices\z/, "index"], [/\Aoxen/, "ox"], [/aliases\z/, "alias"], [/alias\z/, "alias"],
        [/statuses\z/, "status"], [/status\z/, "status"], [/octopi\z/, "octopus"], [/octopus\z/, "octopus"],
        [/viri\z/, "virus"], [/virus\z/, "virus"], [/\Aaxes\z/, "axis"], [/\Aaxis\z/, "axis"], [/crises\z/, "crisis"],
        [/crisis\z/, "crisis"], [/testes\z/, "testis"], [/testis\z/, "testis"], [/shoes\z/, "shoe"], [/oes\z/, "o"],
        [/buses\z/, "bus"], [/bus\z/, "bus"], [/mice\z/, "mouse"], [/lice\z/, "louse"], [/xes\z/, "x"], [/ches\z/, "ch"],
        [/sses\z/, "ss"], [/shes\z/, "sh"], [/movies\z/, "movie"], [/quies\z/, "quy"], [/([^aeiouy])ies\z/, "\\1y"],
        [/lves\z/, "lf"], [/rves\z/, "rf"], [/tives\z/, "tive"], [/hives\z/, "hive"], [/([^f])ves\z/, "\\1fe"],
        [/analyses\z/, "analysis"], [/bases\z/, "basis"], [/diagnoses\z/, "diagnosis"], [/parentheses\z/, "parenthesis"],
        [/prognoses\z/, "prognosis"], [/synopses\z/, "synopsis"], [/theses\z/, "thesis"], [/([ti])a\z/, "\\1um"],
        [/news\z/, "news"], [/ss\z/, "ss"], [/s\z/, ""]
      ].freeze

      # "order_items" => "order_item": only the last word changes.
      def self.singular(name)
        cut = name.rindex("_")
        head = cut ? name[0, cut + 1] : ""
        word = cut ? name[cut + 1, name.length - cut - 1] : name
        return name if UNCOUNTABLE.include?(word)
        return head + IRREGULAR[word] if IRREGULAR.key?(word)

        rule = SINGULAR.find { |pattern, _| word.match?(pattern) }
        rule ? head + word.sub(rule[0], rule[1]) : name
      end

      # "admin/order_items" => "Admin::OrderItemsController"
      def self.controller(path)
        parts = path.split("/").map { |part| part.split("_").map(&:capitalize).join }
        "#{parts.join("::")}Controller"
      end
    end
  end
end
