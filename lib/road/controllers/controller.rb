require_relative "hooks"
require_relative "params"
require_relative "rescues"

class Road
  # The class that an app's ApplicationController inherits from. Each request gets a new one.
  #
  #   class ApplicationController < Road::Controller
  #   end
  #
  #   class BooksController < ApplicationController
  #     def show
  #       book = Book[params[:id].to_i]
  #       return head :not_found if book.nil?
  #
  #       render json: book
  #     end
  #   end
  class Controller
    # An action answered twice, as in Rails: end it with return after render, head or redirect_to.
    class DoubleRenderError < StandardError
      def message = "render, head or redirect_to was called twice in one action: write `return render ...` or `return head ...`"
    end

    # redirect_to was given another site's address.
    class UnsafeRedirectError < StandardError; end

    # :created => 201, by the words of each status. The last two are older names.
    STATUS_CODES = STATUS_TEXT.to_h { |code, text| [text.downcase.delete("'").tr(" -", "__").to_sym, code] }
      .merge(unprocessable_entity: 422, payload_too_large: 413).freeze

    # Spinel answers a send to self with a method of the same name from outside any class, so
    # the receiver is named.
    def self.call_on(controller, name, *args) = controller.send(name, *args)

    # Runs one action. The route has checked that it is a public method. Without an answer it
    # is a 204, as in Rails. record_name is "book" in BooksController, for params.
    def process(action, record_name)
      @record_name = record_name
      return if run_before(action)

      Controller.call_on(self, action)
      head :no_content unless performed? || response.status != 200
      run_after(action)
    rescue StandardError => e
      return if rescued?(e)
      raise unless e.is_a?(Params::Missing) || e.is_a?(Params::Malformed)

      Road.halt(400, { error: e.message })
    end

    private

    def params = @params ||= Params.from(request, @record_name)
    def request = Road.req
    def response = Road.res

    # One of json:, plain: and html:. status: takes a number or a name such as :created.
    def render(json: NOTHING, plain: nil, html: nil, status: nil, location: nil)
      raise DoubleRenderError if performed?

      response.status = status_code(status) if status
      response["location"] = location if location
      if !plain.nil? then response.text(plain.to_s)
      elsif !html.nil? then response.html(html)
      elsif json.equal?(NOTHING) then raise ArgumentError, "render takes json:, plain: or html:"
      else response.json(Controllers::JsonValue.text(json))
      end
      @performed = true
      nil
    end

    # A status without a body.
    def head(status, location: nil)
      raise DoubleRenderError if performed?

      response.status = status_code(status)
      response["location"] = location if location
      @performed = true
      nil
    end

    # Like Rails, it doesn't end the action, and refuses another site without allow_other_host: true.
    def redirect_to(target, status: 302, allow_other_host: nil)
      raise DoubleRenderError if performed?
      raise ArgumentError, "redirect_to takes a path such as \"/books/1\", not #{target.class}" unless target.is_a?(String)
      unless allow_other_host || Road.local_path?(target, max_bytes: 8000) || target.start_with?("#{Road.base_url}/")
        raise UnsafeRedirectError, "redirect_to #{target.inspect} leaves this site: pass allow_other_host: true if it should"
      end

      response.redirect(target, status_code(status))
      @performed = true
      nil
    end

    # True once the request has an answer, also one written with Road's own text, html or stream.
    def performed?
      res = response
      @performed || !res.body.empty? || !(res.file_path || res.stream_block || res.events_block).nil?
    end

    def status_code(status)
      return status if status.is_a?(Integer)

      STATUS_CODES[status.to_sym] || raise(ArgumentError, "no status is called #{status.inspect}: use its number")
    end
  end
end
