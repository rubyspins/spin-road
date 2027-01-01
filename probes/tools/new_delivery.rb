# road new --ci and --docker: what each flag adds, under the app's own name, and nothing else.
require "open3"
require "tmpdir"
require "yaml"

ROAD = File.expand_path("../../bin/road", __dir__)

def files(app) = Dir.glob("**/*", File::FNM_DOTMATCH, base: app).select { |path| File.file?(File.join(app, path)) }

Dir.mktmpdir("road-delivery-probe") do |tmp|
  road = ->(*args) { Open3.capture3(RbConfig.ruby, ROAD, "new", *args, "--path", tmp) }
  road.call("plain")
  plain = files(File.join(tmp, "plain"))

  { "ci" => %w[--ci], "docker" => %w[--docker], "both" => %w[--docker --ci] }.each do |kind, flags|
    dry, _, status = road.call("shop_#{kind}", *flags, "--dry-run")
    puts "#{kind}: dry run #{status.exitstatus}, wrote nothing: #{!Dir.exist?(File.join(tmp, "shop_#{kind}"))}"
    _, _, status = road.call("shop_#{kind}", *flags)
    added = files(File.join(tmp, "shop_#{kind}")) - plain
    listed = added.all? { |path| dry.include?("  #{path}\n") }
    puts "#{kind}: #{status.exitstatus} adds #{added.sort.join(", ")}; the dry run listed them: #{listed}"
  end

  app = File.join(tmp, "shop_both")
  workflow = File.read(File.join(app, ".github/workflows/ci.yml"))
  job = YAML.safe_load(workflow).fetch("jobs").fetch("verify")
  commands = job["steps"].filter_map { |step| step["run"] }.grep(/road (?:setup|verify)/)
  puts "workflow: #{commands.join(", ")}; secrets: #{workflow.include?("secrets.")}"
  dockerfile = File.read(File.join(app, "Dockerfile"))
  puts dockerfile.lines.grep(/\A(?:FROM|COPY|USER|ENV|VOLUME|CMD)/)
  puts "starter's name left: #{[workflow, dockerfile].any? { |text| text.match?(/inventory/i) }}"

  _, err, status = road.call("shop_solid", "--docker", "--frontend", "solid")
  puts "with a frontend: #{status.exitstatus} #{err}"
end
