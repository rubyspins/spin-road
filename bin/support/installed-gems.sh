# Shared by bin/installed-pair and bin/starter-check (sourced, not run). Expects
# ROAD_ROOT, SPINOFF_SOURCE, SPINOFF_REF and WORK. Builds the spin-road gem from a clean
# export of ROAD_ROOT's HEAD and spin-off from SPINOFF_REF, installs only those two
# packages into a scratch GEM_HOME (third-party gems resolve from what is already
# installed; nothing is downloaded or pushed), and defines the helpers below.
fail() { echo "FAIL: $*" >&2; exit 1; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

# 1. Clean roots and packages.
mkdir -p "$WORK/src/road" "$WORK/src/spinoff" "$WORK/packages"
git -C "$ROAD_ROOT" archive HEAD | tar -x -C "$WORK/src/road"
# A full clone: SPINOFF_REF may be a tag, a branch or a commit, and bin/package counts
# the commits.
git clone --quiet "$SPINOFF_SOURCE" "$WORK/src/spinoff-git" 2> /dev/null
git -c advice.detachedHead=false -C "$WORK/src/spinoff-git" checkout --quiet --detach "$SPINOFF_REF"
git -C "$WORK/src/spinoff-git" archive HEAD | tar -x -C "$WORK/src/spinoff"
echo "road:     $(git -C "$ROAD_ROOT" rev-parse --short=12 HEAD)$(git -C "$ROAD_ROOT" diff --quiet HEAD || echo ' (working tree has uncommitted changes, not included)')"
echo "spin-off: $SPINOFF_REF $(git -C "$WORK/src/spinoff-git" rev-parse --short=12 HEAD)"
# Each package as its own repository makes it: bin/package stamps a .dev version with
# its commit. A spin-off release before bin/package existed is built with gem build.
mkdir -p "$WORK/registry/gems"
# bin/package builds a release version only from its tag. Between releases, package a
# throwaway clone of HEAD whose version is marked .dev.
PACKAGE_ROOT=$ROAD_ROOT
release=$(sed -n 's/^  VERSION = "\([0-9.]*\)"$/\1/p' "$ROAD_ROOT/lib/road/version.rb")
if [ -n "$release" ] && ! git -C "$ROAD_ROOT" tag --points-at HEAD | grep -qxF "v$release"; then
  PACKAGE_ROOT="$WORK/src/road-git"
  git clone --quiet "$ROAD_ROOT" "$PACKAGE_ROOT"
  git -C "$PACKAGE_ROOT" checkout --quiet --detach "$(git -C "$ROAD_ROOT" rev-parse HEAD)"
  sed -i.bak "s/^  VERSION = \"$release\"$/  VERSION = \"$release.dev\"/" "$PACKAGE_ROOT/lib/road/version.rb"
  rm "$PACKAGE_ROOT/lib/road/version.rb.bak"
  git -C "$PACKAGE_ROOT" -c user.name=road -c user.email=road@example.test -c commit.gpgsign=false \
    commit --quiet --no-verify -m "Mark $release as .dev" lib/road/version.rb
fi
"$PACKAGE_ROOT/bin/package" --out "$WORK/registry/gems" > "$WORK/packages/road.txt" 2> /dev/null || fail "bin/package (road)"
if [ -x "$WORK/src/spinoff-git/bin/package" ]; then
  "$WORK/src/spinoff-git/bin/package" --out "$WORK/registry/gems" > "$WORK/packages/spin-off.txt" 2> /dev/null || fail "bin/package (spin-off)"
else
  (cd "$WORK/src/spinoff" && gem build --quiet spinoff.gemspec -o "$WORK/registry/gems/spin-off-$(ruby -e 'load "lib/spinoff/version.rb"; print Spinoff::VERSION').gem" > /dev/null 2>&1)
fi
cp "$WORK"/registry/gems/spin-road-*.gem "$WORK/packages/road.gem"
cp "$WORK"/registry/gems/spin-off-*.gem "$WORK/packages/spin-off.gem"
# The two packages as a gem server (file://), for Gemfiles that road new writes with --source.
gem generate_index --quiet -d "$WORK/registry" > /dev/null 2>&1 || fail "gem generate_index"
REGISTRY="file://$WORK/registry"
ROAD_VERSION=$(gem spec "$WORK/packages/road.gem" version 2>/dev/null | sed -n 's/^version: //p')
SPINOFF_VERSION=$(gem spec "$WORK/packages/spin-off.gem" version 2>/dev/null | sed -n 's/^version: //p')
# Bundles name the exact packages: a bare gem "spin-road" would take an installed release over
# a .dev package.
ROAD_GEM="gem \"spin-road\", \"$ROAD_VERSION\""
SPINOFF_GEM="gem \"spin-off\", \"$SPINOFF_VERSION\""
for gem in road spin-off; do
  files=$(tar -xOf "$WORK/packages/$gem.gem" data.tar.gz | tar -tz | sort)
  version=$(gem spec "$WORK/packages/$gem.gem" version 2>/dev/null | sed -n 's/^version: //p')
  echo "$gem $version: $(echo "$files" | wc -l | tr -d ' ') files, sha256 $(sha "$WORK/packages/$gem.gem")"
  echo "$files" > "$WORK/packages/$gem.files"
done
grep -qx "lib/spinoff/sqlite_gem.rb" "$WORK/packages/spin-off.files" || echo "note: spin-off package has no lib/spinoff/sqlite_gem.rb (a release before 0.8.2)"
grep -qx "bin/road-build" "$WORK/packages/road.files" || fail "road package lacks bin/road-build"
grep -qx "bin/road" "$WORK/packages/road.files" || fail "road package lacks bin/road"
grep -qx "bin/road-views" "$WORK/packages/road.files" || fail "road package lacks bin/road-views"
grep -qx "examples/starter/AGENTS.md" "$WORK/packages/road.files" || fail "road package lacks the starter's AGENTS.md"
for file in spin.toml spin-road.rb road.rb sig/road.rbs \
  road/{cable,cli,gzip,page_cache,server,session,signed,sqlite,sqlite_sessions,static_cache,threads,user_agent}.rb; do
  grep -qxF "$file" "$WORK/packages/road.files" || fail "road package lacks $file"
done
if grep -qEv '^(lib/.*|spin[.]toml|(spin-)?road[.]rb|sig/road[.]rbs|road/(cable|cli|gzip|page_cache|server|session|signed|sqlite|sqlite_sessions|static_cache|threads|user_agent)[.]rb|bin/road|bin/road-build|bin/road-views|examples/starter/.*|README.md|CHANGELOG.md|LICENSE)$' "$WORK/packages/road.files"; then
  fail "road package carries unexpected files"
fi

# 2. A scratch gem home holding only the two packages; everything else comes from the
#    gems already installed, read-only.
export GEM_HOME="$WORK/gems"
export GEM_PATH="$GEM_HOME:$(gem env gempath 2>/dev/null)"
gem install --local --no-document --quiet "$WORK/packages/road.gem" "$WORK/packages/spin-off.gem" > /dev/null 2>&1
unset BUNDLE_GEMFILE BUNDLE_PATH BUNDLE_APP_CONFIG RUBYOPT RUBYLIB

bundle_for() { # dir, gem lines...
  local dir=$1; shift
  mkdir -p "$dir"
  { echo 'source "https://rubygems.org"'; printf '%s\n' "$@"; } > "$dir/Gemfile"
  (cd "$dir" && BUNDLE_APP_CONFIG="$dir/.bundle" bundle install --local --quiet) || fail "bundle install in $dir"
}
in_bundle() { (cd "$1" && shift && BUNDLE_APP_CONFIG="$PWD/.bundle" bundle exec "$@"); }

free_port() { ruby -rsocket -e 's = TCPServer.new("127.0.0.1", 0); print s.addr[1]; s.close'; }
wait_port() { for _ in $(seq 1 100); do curl -s -o /dev/null "http://127.0.0.1:$1/" && return 0; sleep 0.1; done; fail "nothing on port $1"; }
request() { # port method path [json]
  if [ -n "${4:-}" ]; then
    curl -s -o /tmp/ip.$$ -w '%{http_code}' -X "$2" -H 'content-type: application/json' -d "$4" "http://127.0.0.1:$1$3"
  else
    curl -s -o /tmp/ip.$$ -w '%{http_code}' -X "$2" "http://127.0.0.1:$1$3"
  fi
  echo " $2 $3 $(cat /tmp/ip.$$)"; rm -f /tmp/ip.$$
}
