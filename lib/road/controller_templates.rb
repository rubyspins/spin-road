# What `road generate resource --controller` writes in place of routes with blocks: a controller,
# ApplicationController when the app has none, and the changes to the model and its test.
# No filesystem IO. CRuby only, never required by an app.
require_relative "controllers/names"

class Road
  module ControllerTemplates
    ACTIONS = %w[index show create update destroy].freeze
    PERMIT = /^  # Picks only PERMITTED.*?(?=^  def self\.error_fields)/m
    UNKNOWN = /^unknown = .*?\n\n/m

    def self.application_controller
      <<~RUBY
        # What every controller has. Put a before_action for all of them here.
        class ApplicationController < Road::Controller
          private

          def not_found = render(json: { error: "not_found" }, status: :not_found)
        end
      RUBY
    end

    def self.controller(model, plural, fields)
      record = Controllers::Names.singular(plural)
      <<~RUBY
        # Who may use these actions is up to you: everyone may, until a before_action stops them.
        class #{Controllers::Names.controller(plural)} < ApplicationController
          before_action :set_#{record}, only: %i[show update destroy]

          def index
            page = #{model}.order(:id).page(Road.page_number, per: 25)
            Road.link_pages page # the Link header says where the next page is
            render json: page.rows
          end

          def show
            render json: @#{record}
          end

          def create
            @#{record} = #{model}.new(#{record}_params.to_h)
            save_and_render :created
          end

          def update
            @#{record}.set(#{record}_params.to_h)
            save_and_render :ok
          end

          def destroy
            @#{record}.destroy
            head :no_content
          end

          private

          def set_#{record}
            @#{record} = #{model}[params[:id].to_i]
            not_found if @#{record}.nil?
          end

          def #{record}_params
            params.expect(#{record}: #{filters(fields)})
          end

          def save_and_render(status)
            unless @#{record}.valid?
              return render json: { error: "invalid", fields: #{model}.error_fields(@#{record}) }, status: :unprocessable_entity
            end

            @#{record}.save
            render json: @#{record}, status: status
          end
        end
      RUBY
    end

    # A json column takes what is inside an object as it is.
    def self.filters(fields)
      json, plain = fields.partition { |field| field.type == :json }
      return "%i[#{plain.map(&:name).join(" ")}]" if json.empty?

      "[#{[*plain.map { |field| ":#{field.name}" }, "{ #{json.map { |field| "#{field.name}: {}" }.join(", ")} }"].join(", ")}]"
    end

    # params.expect picks the fields, so the model needs no permit of its own.
    def self.model(text)
      raise ArgumentError, "the model template has no permit" unless text.match?(PERMIT)

      text.sub(PERMIT, "")
    end

    # As in Rails, a field that is not permitted is left out.
    def self.test(text, plural)
      swapped = text.sub(UNKNOWN) do |lines|
        "#{lines.lines.first}check \"unknown field is left out\", \"\#{unknown.status} \#{JSON.parse(unknown.body).key?(\"unexpected_field\")}\", \"201 false\"\n" \
          "empty = client.request(\"POST\", \"/#{plural}\", headers: json, body: \"{}\")\n" \
          "check \"nothing sent\", empty.status, 400\n\n"
      end
      raise ArgumentError, "the resource test has no check of an unknown field" if swapped == text

      swapped
    end
  end
end
