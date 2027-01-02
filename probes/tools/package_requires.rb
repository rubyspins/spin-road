# As a Spinel package, Road answers `require "road/NAME"` from road/NAME.rb. Every feature an
# app can require needs its file there; the developer tools, which run on CRuby only, do not.
TOOLS = %w[
  agents_command app_file app_generator app_loader authentication_command authentication_templates build controller_templates db_command dev_server doctor_command email_confirmation_command email_confirmation_templates email_previews emails_command file_batch frontend frozen_literals i18n_command migration_plan model_command native_check nio_transport password_reset_command password_reset_templates paths_command profile_app profile_command
  rack_middleware resource_access resource_command resource_field resource_lists resource_templates routes_command setup_command spin_manifest spin_up_command sql_text
  template toolchain two_factor_command two_factor_templates verify_command verify_stage verify_tests views_command
].freeze

root = File.expand_path("../..", __dir__)
features = Dir[File.join(root, "lib/road/*.rb")].map { |f| File.basename(f, ".rb") }.sort - TOOLS
features.each do |name|
  file = File.join(root, "road", "#{name}.rb")
  puts "#{name}: #{File.file?(file) && File.read(file).include?("../lib/road/#{name}\"") ? "ok" : "road/#{name}.rb is missing or requires something else"}"
end
puts "road/ without a feature: #{(Dir[File.join(root, "road/*.rb")].map { |f| File.basename(f, ".rb") } - features).sort.inspect}"
