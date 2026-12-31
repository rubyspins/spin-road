# `road emails [--print]`: the emails an app sends, to look at while developing. No page of the app
# shows them, so there is nothing to close in production. CRuby only, never required by an app.
require "cgi/escape"
require "fileutils"
require "json"
require "rbconfig"
require "tmpdir"
require_relative "app_file"
require_relative "db_command"
require_relative "verify_command"

class Road
  class EmailsCommand
    PAGE = "build/emails.html"
    SCRIPT = File.join(__dir__, "email_previews.rb")
    TIMEOUT = 60

    def self.help(program = "road emails")
      <<~TEXT
        #{program} [--print]
          In an app that sends email: writes every email it sends to #{PAGE}, for you to
          open. The app's own code makes them for a made-up account on a temporary database, so
          the links look real and lead nowhere. Sends nothing. Add your own emails in
          test/email_previews.rb. --print shows them here instead. For development only.
      TEXT
    end

    def self.run(argv, program = "road emails", out: $stdout, err: $stderr, env: ENV)
      if argv.intersect?(%w[-h --help])
        out.print help(program)
        return 0
      end
      unless [[], ["--print"]].include?(argv)
        err.puts "road: usage: #{help(program).lines.first.strip}"
        return 2
      end
      previews, problem = render(Dir.pwd, env)
      if problem
        err.puts "road: #{problem}"
        return 1
      end
      argv.empty? ? write(previews, out) : out.puts(previews.map { |preview| text(preview) }.join("\n"))
      0
    end

    # [app, the variable that names its database, nil], or what is wrong last.
    def self.find(dir, env)
      production = DbCommand.production_env_var(env)
      return [nil, nil, "emails is for development only (refusing under #{production}=production)"] if production

      path = File.join(dir, "app.rb")
      return [nil, nil, "no app.rb and Gemfile here: run road emails in the directory of an app made by road new"] unless
        File.file?(path) && File.file?(File.join(dir, "Gemfile"))

      source = File.read(path, encoding: "UTF-8")
      app, problem = AppFile.read(source)
      return [nil, nil, problem] if problem

      variable = source[VerifyCommand::DATABASE, 1]
      return [app, variable, nil] if variable

      [nil, nil, "app.rb must take its SQLite path from a variable, as road new writes it, so that this can use a temporary database"]
    end

    # [previews, nil], or [nil, what is wrong].
    def self.render(dir, env)
      app, variable, problem = find(dir, env)
      return [nil, problem] if problem

      Dir.mktmpdir("road-emails") do |tmp|
        output = File.join(tmp, "emails.json")
        settings = { variable => File.join(tmp, "emails.sqlite3"), "SMTP_HOST" => nil }
        runner = Verify::Runner.new(dir, settings, log: File.join(tmp, "output"), timeout: TIMEOUT)
        ran = runner.run(RbConfig.ruby, "-rbundler/setup", SCRIPT, app.app_module, output)
        return [nil, "the emails did not finish in #{TIMEOUT} seconds"] if ran.timed_out?
        return [nil, ran.telling.delete_prefix("road: ")] unless ran.ok?

        [JSON.parse(File.read(output), symbolize_names: true), nil]
      end
    end

    def self.write(previews, out)
      FileUtils.mkdir_p(File.dirname(PAGE))
      File.write(PAGE, page(previews))
      previews.each { |preview| out.puts "#{preview[:name]}: #{subjects(preview)}" }
      out.puts "open #{PAGE}"
    end

    def self.subjects(preview) = preview[:messages].empty? ? "sent no email" : preview[:messages].map { |message| message[:subject] }.join(", ")

    def self.text(preview)
      messages = preview[:messages].map do |message|
        "From: #{message[:from]}\nTo: #{message[:to]}\nSubject: #{message[:subject]}\n\n#{message[:text].empty? ? message[:html] : message[:text]}"
      end
      "== #{preview[:name]}\n#{messages.empty? ? "sent no email\n" : messages.join("\n")}"
    end

    def self.section(preview)
      messages = preview[:messages].map { |message| message_html(message.transform_values { |value| CGI.escapeHTML(value) }) }
      "<h2>#{CGI.escapeHTML(preview[:name])}</h2>\n#{messages.empty? ? "<p>Sent no email.</p>\n" : messages.join}"
    end

    # An HTML email goes in a frame without scripts, and cannot load anything.
    def self.message_html(escaped)
      html, text = escaped.values_at(:html, :text)
      bodies = []
      bodies << %(<iframe sandbox title="HTML" srcdoc="#{html}"></iframe>\n) unless html.empty?
      bodies << "<pre>#{text}</pre>\n" unless text.empty?
      "<p>From: #{escaped[:from]}<br>To: #{escaped[:to]}<br>Subject: <strong>#{escaped[:subject]}</strong></p>\n#{bodies.join}"
    end

    def self.page(previews)
      <<~HTML
        <!doctype html>
        <html lang="en">
        <meta charset="utf-8">
        <meta http-equiv="content-security-policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:">
        <meta name="viewport" content="width=device-width">
        <title>Emails</title>
        <style>
          body { font: 1rem/1.5 system-ui, sans-serif; max-width: 44rem; margin: 2rem auto; padding: 0 1rem }
          pre, iframe { box-sizing: border-box; width: 100%; padding: 1rem; border: 1px solid #ccc; border-radius: 4px; background: #fff; color: #111 }
          pre { white-space: pre-wrap; overflow-wrap: anywhere }
          iframe { height: 24rem }
        </style>
        <h1>Emails</h1>
        #{previews.map { |preview| section(preview) }.join("\n")}</html>
      HTML
    end
  end
end
