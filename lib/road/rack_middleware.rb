# frozen_string_literal: true

# Finds Rack middleware in an app's config.ru, for the developer tools (road doctor,
# road build, road-build). CRuby tooling only; never part of an app.
#
# Middleware wraps the app only under Rack. The native binary serves the Road app
# itself, so a `use Rack::Attack` (rate limiting, CORS, auth) that works on CRuby is
# missing natively. Behaviour that must hold on both runtimes belongs inside Road:
# around/before/after filters and Road's own parts (docs/coming-from-sinatra-or-roda.md, "Rack middleware").
#
# config.ru is parsed (Prism), never run. Found: `use X` in any form (parentheses, several
# lines, inside if/unless or a block, computed arguments), and `send(:use, ...)`.
# Uncertain, so reported too: a config.ru that does not parse or cannot be read, a `use`
# whose middleware is not a constant, and eval/instance_eval. Not seen: middleware added
# by another file that config.ru loads, or by a Rack::Builder built elsewhere.
require_relative "build"

class Road
  module RackMiddleware
    # file: config.ru's path; line: 1-based, or nil; name: the constant, or nil when it
    # is computed; certain: false for what could not be checked.
    Finding = Struct.new(:file, :line, :name, :certain, :reason)

    SENDS = %i[send public_send __send__].freeze
    EVALS = %i[eval instance_eval instance_exec class_eval module_eval].freeze

    # The config.ru files that apply to an app: the one beside the entry file and the
    # one at the project root. Parents beyond the root are not read.
    def self.configs(dir) = Build.app_dirs(dir).map { |d| File.join(d, "config.ru") }.select { |path| File.exist?(path) }

    # Every finding in the config.ru files for dir (see configs).
    def self.scan(dir) = configs(dir).flat_map { |path| inspect_file(path) }

    def self.inspect_file(path)
      source = begin
        File.read(path, encoding: "UTF-8")
      rescue SystemCallError, IOError => e
        return [Finding.new(path, nil, nil, false, "cannot be read (#{e.class.name.split("::").last})")]
      end
      begin
        require "prism"
      rescue LoadError
        return [Finding.new(path, nil, nil, false, "cannot be parsed here (no prism)")]
      end
      result = Prism.parse(source)
      return [Finding.new(path, result.errors.first.location.start_line, nil, false, "does not parse as Ruby")] unless result.errors.empty?

      found = []
      walk(result.value) { |node| found.concat(classify(path, node)) }
      found
    end

    def self.walk(node, &block)
      node.compact_child_nodes.each do |child|
        yield child
        walk(child, &block)
      end
    end

    def self.classify(path, node)
      return [] unless node.is_a?(Prism::CallNode)

      line = node.location.start_line
      args = node.arguments ? node.arguments.arguments : []
      if node.name == :use
        [middleware(path, line, args.first)]
      elsif SENDS.include?(node.name) && (args.first.is_a?(Prism::SymbolNode) || args.first.is_a?(Prism::StringNode)) && args.first.unescaped == "use"
        [middleware(path, line, args[1])]
      elsif EVALS.include?(node.name)
        [Finding.new(path, line, nil, false, "runs code that cannot be checked (#{node.name})")]
      else
        []
      end
    end

    def self.middleware(path, line, arg)
      # A constant path may have a computed receiver or contain comments.
      # Only display a literal constant name, never a computed expression.
      if (arg.is_a?(Prism::ConstantReadNode) || arg.is_a?(Prism::ConstantPathNode)) &&
         arg.slice.match?(/\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*\z/)
        Finding.new(path, line, arg.slice, true, "adds Rack middleware")
      else
        Finding.new(path, line, nil, false, "adds Rack middleware whose class is computed")
      end
    end

    # One line per finding: file:line and the constant, never the arguments.
    def self.describe(finding, base = Dir.pwd)
      file = finding.file.start_with?("#{base}/") ? finding.file.delete_prefix("#{base}/") : finding.file
      where = finding.line ? "#{file}:#{finding.line}" : file
      what = finding.name ? "#{finding.reason} #{finding.name}" : finding.reason
      "#{where}: #{what}"
    end

    CONSEQUENCE = "The native binary serves the Road app without config.ru, so Rack middleware " \
                  "does not run there: what it does on CRuby (auth, rate limits, headers) is missing natively."
    REMEDY = "Move what both runtimes need into Road (around, before and after filters, csrf_protection, cors) " \
             "and keep development-only middleware off the native path; or build anyway with --allow-rack-middleware."

    # The doctor's summary, or nil when nothing was found.
    def self.warning(dir)
      found = scan(dir)
      return nil if found.empty?

      "#{found.map { |f| describe(f, File.expand_path(dir)) }.join("; ")}. #{CONSEQUENCE}"
    end
  end
end
