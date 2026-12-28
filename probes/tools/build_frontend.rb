# frozen_string_literal: true

# CRuby-only probe for `road test` frontend checks and `road build` / `road-build`
# staged binary + OUTPUT.assets/ pair with rollback on frontend failure, rollback on
# compiler failure, --no-assets skip, test-entry auto-skip, and backend-only build
# without pnpm. Uses fake spinel/pnpm scripts so it runs offline in < 2 seconds.
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../lib/road/version"
require_relative "../../lib/road/frontend"

ROOT = File.expand_path("../..", __dir__)
ROAD = File.join(ROOT, "bin/road")
ROAD_BUILD = File.join(ROOT, "bin/road-build")

Dir.mktmpdir("road-build-fe") do |base|
  tmp = File.realpath(base)
  fake_spinel = File.join(tmp, "fake_spinel")
  fake_bin = File.join(tmp, "fake_bin")
  no_pnpm_bin = File.join(tmp, "no_pnpm_bin")
  FileUtils.mkdir_p([File.join(fake_spinel, "bin"), fake_bin, no_pnpm_bin])

  # Fake git repo at Road::SPINEL + fake bin/spinel
  File.write(File.join(fake_bin, "git"), "#!/bin/sh\necho #{Road::SPINEL}\n")
  File.write(File.join(no_pnpm_bin, "git"), "#!/bin/sh\necho #{Road::SPINEL}\n")
  File.chmod(0o755, File.join(fake_bin, "git"))
  File.chmod(0o755, File.join(no_pnpm_bin, "git"))

  File.write(File.join(fake_spinel, "bin", "spinel"), <<~SH)
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo "spinel #{Road::SPINEL[0, 12]}"; exit 0; fi
    if [ "${FAKE_SPINEL_FAIL:-0}" = "1" ]; then
      echo "simulated spinel compile error" >&2
      exit 1
    fi
    out=""
    prev=""
    for arg in "$@"; do
      if [ "$prev" = "-o" ]; then out="$arg"; fi
      prev="$arg"
    done
    printf '#!/bin/sh\\necho "binary:%s"\\n' "${FAKE_BUILD_TAG:-v1}" > "$out"
    chmod +x "$out"
    exit 0
  SH
  File.chmod(0o755, File.join(fake_spinel, "bin", "spinel"))

  File.write(File.join(fake_bin, "node"), "#!/bin/sh\necho v22.15.0\n")
  File.write(File.join(fake_bin, "pnpm"), <<~SH)
    #!/bin/sh
    if [ "$1" = "--version" ]; then echo 12.18.0; exit 0; fi
    if [ "$1" = "run" ] && [ "$2" = "typecheck" ]; then
      if [ "${FAKE_TC_FAIL:-0}" = "1" ]; then echo "typecheck boom" >&2; exit 1; fi
      echo "tc ok"; exit 0
    fi
    if [ "$1" = "run" ] && [ "$2" = "test" ]; then echo "vitest ok"; exit 0; fi
    if [ "$1" = "run" ] && [ "$2" = "build" ]; then
      if [ "${FAKE_FE_FAIL:-0}" = "1" ]; then echo "vite build boom" >&2; exit 1; fi
      out="$4"
      if [ -n "$FAKE_LINK_DIR" ]; then ln -s "$FAKE_LINK_DIR" "$out"; exit 0; fi
      mkdir -p "$out/assets"
      printf '<html>%s</html>\\n' "${FAKE_BUILD_TAG:-v1}" > "$out/index.html"
      printf 'console.log("%s")\\n' "${FAKE_BUILD_TAG:-v1}" > "$out/assets/index-Ab12Cd34.js"
      printf 'SECRET=1\\n' > "$out/.env"
      printf '{}' > "$out/assets/index-Ab12Cd34.js.map"
      exit 0
    fi
    exit 1
  SH
  File.chmod(0o755, File.join(fake_bin, "node"))
  File.chmod(0o755, File.join(fake_bin, "pnpm"))

  ruby_dir = File.dirname(RbConfig.ruby)
  fe_env = {
    "PATH" => "#{fake_bin}:#{ruby_dir}:/bin:/usr/bin",
    "SPINEL_ROOT" => fake_spinel,
    "HOME" => tmp,
    "LANG" => "en_US.UTF-8"
  }
  no_pnpm_env = {
    "PATH" => "#{no_pnpm_bin}:#{ruby_dir}:/bin:/usr/bin",
    "SPINEL_ROOT" => fake_spinel,
    "HOME" => tmp,
    "LANG" => "en_US.UTF-8"
  }

  # Set up opted-in app
  app = File.join(tmp, "bookstore")
  fe = File.join(app, "frontend")
  FileUtils.mkdir_p([fe, File.join(app, "test"), File.join(app, "bin"), File.join(fe, "node_modules", ".bin")])
  File.write(File.join(app, "road.frontend.json"), Road::Frontend.default_manifest(adapter: "demo"))
  File.write(File.join(fe, "package.json"), JSON.generate({
    "name" => "bookstore-frontend",
    "engines" => { "node" => ">=22.12.0", "pnpm" => ">=10.0.0" },
    "scripts" => { "typecheck" => "tsc", "test" => "vitest run", "build" => "vite build" }
  }))
  File.write(File.join(fe, "pnpm-lock.yaml"), "lockfileVersion: '9.0'\n")
  File.write(File.join(fe, "node_modules", ".modules.yaml"), "layoutVersion: 5\n")
  File.write(File.join(app, "server.rb"), "puts 'server'\n")
  File.write(File.join(app, "test", "app_test.rb"), "puts 'test'\n")
  File.write(File.join(app, "bin", "check"), "#!/bin/sh\necho 'bin-check ok'\n")
  File.chmod(0o755, File.join(app, "bin", "check"))

  # 1. road test runs frontend checks then bin/check; fails fast on frontend error
  out, _, st = Open3.capture3(fe_env, RbConfig.ruby, ROAD, "test", "--offline", chdir: app, unsetenv_others: true)
  puts "road_test_ok: exit=#{st.exitstatus} tc=#{out.include?("frontend: typecheck: ok")} vitest=#{out.include?("frontend: test: ok")} check=#{out.include?("bin-check ok")}"

  out_f, err_f, st_f = Open3.capture3(fe_env.merge("FAKE_TC_FAIL" => "1"), RbConfig.ruby, ROAD, "test", "--offline", chdir: app,
    unsetenv_others: true)
  puts "road_test_fail: exit=#{st_f.exitstatus} msg=#{err_f.include?("frontend: typecheck: failed")} skipped_check=#{!out_f.include?("bin-check ok")}"

  # 2. road build server.rb -o build/bookstore (v1): produces binary + sanitized bookstore.assets/
  _, err_v1, st_v1 = Open3.capture3(fe_env.merge("FAKE_BUILD_TAG" => "v1"), RbConfig.ruby, ROAD_BUILD, "server.rb", "-o", "build/bookstore",
    chdir: app, unsetenv_others: true)
  bin_out = File.join(app, "build", "bookstore")
  assets_out = File.join(app, "build", "bookstore.assets")
  kept = Dir.glob("**/*", File::FNM_DOTMATCH, base: assets_out).reject { |p| p == "." || p == ".." || p.end_with?("/.", "/..") }.sort
  puts "build_v1: exit=#{st_v1.exitstatus} bin=#{File.executable?(bin_out)} assets=#{kept.join(",")} html=#{File.read(File.join(assets_out,
    "index.html")).strip} summary=#{err_v1.include?("bookstore.assets/")}"

  # 3. Failed frontend build preserves v1 binary AND v1 assets!
  _, err_fe_fail, st_fe_fail = Open3.capture3(fe_env.merge("FAKE_BUILD_TAG" => "v2", "FAKE_FE_FAIL" => "1"), RbConfig.ruby, ROAD_BUILD, "server.rb",
    "-o", "build/bookstore", chdir: app, unsetenv_others: true)
  puts "rollback_fe_fail: exit=#{st_fe_fail.exitstatus} msg=#{err_fe_fail.include?("unchanged")} bin_v1=#{File.read(bin_out).include?("binary:v1")} html_v1=#{File.read(File.join(
    assets_out, "index.html"
)).strip == "<html>v1</html>"}"

  # Reject a symlink at the root before cleaning dotfiles in the staged output.
  File.write(File.join(fe, ".keep"), "keep")
  _, _, linked = Open3.capture3(fe_env.merge("FAKE_LINK_DIR" => fe), RbConfig.ruby, ROAD_BUILD, "server.rb", "-o", "build/bookstore", chdir: app,
    unsetenv_others: true)
  raise "followed staged symlink" if linked.success? || !File.file?(File.join(fe, ".keep"))

  # 4. Failed Spinel build preserves v1 binary AND v1 assets (no leftover staged dirs)!
  _, err_sp_fail, st_sp_fail = Open3.capture3(fe_env.merge("FAKE_BUILD_TAG" => "v2", "FAKE_SPINEL_FAIL" => "1"), RbConfig.ruby, ROAD_BUILD,
    "server.rb", "-o", "build/bookstore", chdir: app, unsetenv_others: true)
  leftovers = Dir.children(File.join(app, "build")).select { |n| n.start_with?(".") || n.end_with?(".new") }
  puts "rollback_spinel_fail: exit=#{st_sp_fail.exitstatus} msg=#{err_sp_fail.include?("unchanged")} bin_v1=#{File.read(bin_out).include?("binary:v1")} html_v1=#{File.read(File.join(
    assets_out, "index.html"
)).strip == "<html>v1</html>"} clean=#{leftovers.empty?}"

  # 5. Successful v2 build atomically updates BOTH binary and assets with no leftover backups
  _, _, st_v2 = Open3.capture3(fe_env.merge("FAKE_BUILD_TAG" => "v2"), RbConfig.ruby, ROAD_BUILD, "server.rb", "-o", "build/bookstore", chdir: app,
    unsetenv_others: true)
  leftovers2 = Dir.children(File.join(app, "build")).select { |n| n.start_with?(".") || n.end_with?(".new") }
  puts "build_v2: exit=#{st_v2.exitstatus} bin_v2=#{File.read(bin_out).include?("binary:v2")} html_v2=#{File.read(File.join(assets_out,
    "index.html")).strip == "<html>v2</html>"} clean=#{leftovers2.empty?}"

  # 6. test/app_test.rb build and --no-assets build skip frontend assets
  _, _, st_test_bin = Open3.capture3(no_pnpm_env, RbConfig.ruby, ROAD_BUILD, "test/app_test.rb", "-o", "build/app_test", chdir: app,
    unsetenv_others: true)
  _, _, st_no_assets = Open3.capture3(no_pnpm_env, RbConfig.ruby, ROAD_BUILD, "server.rb", "-o", "build/bin_only", "--no-assets", chdir: app,
    unsetenv_others: true)
  puts "skip_assets: test_bin=#{st_test_bin.exitstatus} no_test_assets=#{!File.exist?(File.join(app, "build",
    "app_test.assets"))} no_assets_flag=#{st_no_assets.exitstatus} no_bin_only_assets=#{!File.exist?(File.join(app, "build", "bin_only.assets"))}"

  # 7. Backend-only project (no road.frontend.json) builds cleanly without pnpm
  plain = File.join(tmp, "plain")
  FileUtils.mkdir_p(plain)
  File.write(File.join(plain, "server.rb"), "puts 'plain'\n")
  _, _, st_plain = Open3.capture3(no_pnpm_env, RbConfig.ruby, ROAD_BUILD, "server.rb", "-o", "build/plain", chdir: plain, unsetenv_others: true)
  puts "backend_only: exit=#{st_plain.exitstatus} bin=#{File.executable?(File.join(plain, "build",
    "plain"))} no_assets=#{!File.exist?(File.join(plain, "build", "plain.assets"))}"
end
