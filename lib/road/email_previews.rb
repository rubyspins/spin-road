# Renders an app's emails for `road emails`, in a process of its own: ruby email_previews.rb
# MODULE OUTPUT. The app's own code writes them, on the empty database that the environment names,
# for an account that exists only there. Nothing is sent. CRuby only, never required by an app.
require "json"

# test/email_previews.rb adds the emails of the app's own:
#
#   EmailPreviews.add("order shipped") { |account| OrderEmail.deliver(account) }
module EmailPreviews
  ADDRESS = "ada@example.com"
  OWN = "test/email_previews.rb"

  @previews = []
  @messages = []

  class << self
    attr_reader :messages

    def add(name, &block) = @previews << [name, block]

    def render
      account = nil
      if defined?(::Authentication)
        ::Authentication.create(ADDRESS, "correct horse battery")
        account = ::Account.where(email: ADDRESS).first
      end
      @previews.map do |name, block|
        @messages.clear
        block.call(account)
        ::Jobs.work if defined?(::Jobs)
        { name:, messages: @messages.dup }
      end
    end
  end

  # Keeps what a message is made from, before it is encoded.
  module Kept
    def new(**options)
      EmailPreviews.messages << { text: "", html: "", **options.slice(:from, :to, :subject, :text, :html) }
      super
    end
  end

  module NotSent
    def deliver(message) = message.message_id
  end
end

app_module, output = ARGV
require File.expand_path("app.rb")
abort "road: this app sends no email: run road generate password-reset first" unless defined?(SpinMail::Message)

Object.const_get(app_module).migrate
SpinMail::Message.singleton_class.prepend(EmailPreviews::Kept)
[SpinMail::SMTP, SpinMail::FileDelivery].each { |delivery| delivery.prepend(EmailPreviews::NotSent) }
EmailPreviews.add("password reset") { |account| PasswordReset.ask(account.email) } if defined?(PasswordReset)
EmailPreviews.add("email confirmation") { |account| EmailConfirmation.ask(account) } if defined?(EmailConfirmation)
require File.expand_path(EmailPreviews::OWN) if File.file?(EmailPreviews::OWN)
File.write(output, JSON.generate(EmailPreviews.render))
