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

    # Runs one action. The route has checked that it is a public method. Without an answer
    # it is its template, or else a 204, as in Rails.
    def process(endpoint, path_values)
      @endpoint = endpoint
      @path_values = path_values
      action = endpoint.action
      return if run_before(action)

      Controller.call_on(self, action)
      render_own_template unless performed?
      run_after(action)
    rescue StandardError => e
      return if rescued?(e)
      raise unless e.is_a?(Params::Missing) || e.is_a?(Params::Malformed)

      Road.halt(400, { error: e.message })
    end

    private

    def params = @params ||= Params.from(request, @endpoint.record_name, @path_values)
    def request = Road.req
    def response = Road.res

    # A template, such as :new, or one of json:, plain: and html:. status: takes a number or a
    # name such as :created, and layout: false leaves the layout out.
    def render(template = nil, status: nil, location: nil, layout: nil, **content)
      raise DoubleRenderError if performed?

      response.status = status_code(status) if status
      response["location"] = location if location
      template ? response.html(template_html(template.to_s, layout != false)) : render_content(content)
      @performed = true
      nil
    end

    def render_content(content)
      kind, value = content.first
      raise ArgumentError, "render takes one of a template such as :new, json:, plain: and html:" if content.length != 1

      case kind
      when :json then response.json(Controllers::JsonValue.text(value))
      when :plain then response.text(value.to_s)
      when :html then response.html(value.to_s)
      else raise ArgumentError, "render has no #{kind}: it takes a template such as :new, json:, plain: or html:"
      end
    end

    # Views::Actions, which road views writes, has the app's templates in place of this.
    def view_html(_name, _layout) = nil

    def template_html(template, layout)
      name = template.include?("/") ? template : "#{@endpoint.path}/#{template}"
      view_html(name, layout) ||
        raise(ArgumentError, "no template views/#{name}.erb: add it, run road views, and include Views::Actions in ApplicationController")
    end

    def render_own_template
      html = view_html("#{@endpoint.path}/#{@endpoint.action}", true)
      return response.html(html) if html

      head :no_content if response.status == 200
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

      location = target.to_s # the signatures promise a String, which the native build relies on
      unless allow_other_host || Road.local_path?(location, max_bytes: 8000) || location.start_with?("#{Road.base_url}/")
        raise UnsafeRedirectError, "redirect_to #{location.inspect} leaves this site: pass allow_other_host: true if it should"
      end

      response.redirect(location, status_code(status))
      @performed = true
      nil
    end

    # True once the request has an answer, also one written with Road's own text, html or stream.
    def performed?
      res = response
      @performed || !res.body.empty? || !(res.file_path || res.stream_block || res.events_block).nil?
    end

    def status_code(status)
      code = status.is_a?(Integer) ? status : STATUS_CODES[status.to_sym]
      raise ArgumentError, "no status is called #{status.inspect}: use its number" if code.nil?

      code.to_i
    end
  end
end
