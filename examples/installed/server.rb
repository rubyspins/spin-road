# The native entry: road-build compiles this file into one executable.
#
#   bundle exec road-build server.rb -o build/app
#   NOTES_DB=notes.sqlite3 build/app migrate
#   NOTES_DB=notes.sqlite3 PORT=4593 build/app serve      # BIND defaults to 127.0.0.1
require_relative "app"
require "road/server"

case ARGV.empty? ? "serve" : ARGV[0]
when "migrate"
  puts "notes: #{Notes.path} at schema version #{Notes.migrate}"
when "serve"
  Road::Server.from_env(NotesApp.handler).run
else
  warn "usage: app [migrate|serve]"
  exit 2
end
