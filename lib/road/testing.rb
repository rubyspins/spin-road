# frozen_string_literal: true

require_relative "../road"

class Road
  # An in-process client for assertions against the same app on CRuby and Spinel.
  module Testing
    class UnsupportedResponse < StandardError; end

    class Result
      attr_reader :status, :body

      def initialize(status, headers, body)
        @status = status
        @headers = headers
        @body = body
      end

      def header(name) = header_values(name).first

      def header_values(name) = @headers.fetch(name.downcase, [])
    end

    class Client
      def initialize(app)
        @app = app
      end

      def get(target, headers: {}, remote_addr: "127.0.0.1")
        request("GET", target, headers: headers, remote_addr: remote_addr)
      end

      def request(method, target, headers: {}, body: "", remote_addr: "127.0.0.1")
        path, query = target.split("?", 2)
        head = +""
        headers.each do |name, value|
          head << Road::Response.header_safe(name) << ": " << Road::Response.header_safe(value.to_s) << "\r\n"
        end

        raw = @app.serve(method, path, query || "", head, body, +"", nil, "HTTP/1.1", remote_addr.nil? ? "" : remote_addr).b
        if @app.handler.file_to_send
          raise UnsupportedResponse, "streamed file responses are unavailable in the test client"
        end
        if @app.handler.stream_to_send
          raise UnsupportedResponse, "streamed responses are unavailable in the test client"
        end
        if @app.handler.events_to_send
          raise UnsupportedResponse, "event streams are unavailable in the test client"
        end

        parse(raw)
      end

      private

      def parse(raw)
        separator = raw.index("\r\n\r\n")
        lines = raw.byteslice(0, separator).split("\r\n")
        status = lines.shift.split(" ", 3)[1].to_i
        if status == 101
          raise UnsupportedResponse, "protocol upgrades are unavailable in the test client"
        end

        headers = {}
        lines.each do |line|
          name, value = line.split(":", 2)
          key = name.downcase
          values = (headers[key] ||= [])
          values << value.delete_prefix(" ")
        end
        Result.new(status, headers, raw.byteslice(separator + 4..))
      end
    end
  end
end
