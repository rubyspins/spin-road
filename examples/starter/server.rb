# The entry point on both runtimes. Natively, road-build compiles this file:
#
#   bundle exec road-build server.rb -o build/inventory
#   build/inventory migrate
#   PORT=4593 build/inventory              # serve; BIND defaults to 127.0.0.1
#
# On CRuby: bundle exec ruby server.rb migrate, then bundle exec puma config.ru, both with
# RUBYOPT=--enable-frozen-string-literal to freeze string literals as Spinel does.
require_relative "app"
require "road/server"
require "road/cli"

cli = Road::CLI.new("inventory")
cli.command("serve", "Serve HTTP until SIGTERM") do |_args|
  Road::Server.from_env(InventoryApp.handler).run
  0
end
cli.command("migrate", "Apply pending migrations") do |_args|
  puts "inventory: #{Inventory.path} at schema version #{Inventory.migrate}"
  0
end
cli.default("serve")
exit cli.run(ARGV)
