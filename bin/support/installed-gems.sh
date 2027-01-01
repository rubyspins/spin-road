# shellcheck shell=bash disable=SC2034 # its variables are for the scripts that source it
# Shared by bin/installed-pair and bin/starter-check (sourced, not run). Expects
# ROAD_ROOT, SPINOFF_SOURCE, SPINOFF_REF and WORK. Builds the spin-road gem from a clean
# export of ROAD_ROOT's HEAD and spin-off from SPINOFF_REF, installs only those two
# packages into a scratch GEM_HOME (third-party gems resolve from what is already
# installed; nothing is downloaded or pushed), and defines the helpers below.
fail() { echo "FAIL: $*" >&2; exit 1; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

# 1. Clean roots and packages.
SPIN_MOVE_SOURCE=${SPIN_MOVE_SOURCE:-https://github.com/rubyspins/spin-move.git}
SPIN_MOVE_REF=${SPIN_MOVE_REF:-v0.1.1}
mkdir -p "$WORK/src/road" "$WORK/src/spinoff" "$WORK/src/spin-move" "$WORK/packages"
git -C "$ROAD_ROOT" archive HEAD | tar -x -C "$WORK/src/road"
# A full clone: SPINOFF_REF may be a tag, a branch or a commit, and bin/package counts
# the commits.
git clone --quiet "$SPINOFF_SOURCE" "$WORK/src/spinoff-git" 2> /dev/null
git -c advice.detachedHead=false -C "$WORK/src/spinoff-git" checkout --quiet --detach "$SPINOFF_REF"
git -C "$WORK/src/spinoff-git" archive HEAD | tar -x -C "$WORK/src/spinoff"
git clone --quiet "$SPIN_MOVE_SOURCE" "$WORK/src/spin-move-git" 2> /dev/null
git -c advice.detachedHead=false -C "$WORK/src/spin-move-git" checkout --quiet --detach "$SPIN_MOVE_REF"
git -C "$WORK/src/spin-move-git" archive HEAD | tar -x -C "$WORK/src/spin-move"
echo "road:      $(git -C "$ROAD_ROOT" rev-parse --short=12 HEAD)$(git -C "$ROAD_ROOT" diff --quiet HEAD || echo ' (working tree has uncommitted changes, not included)')"
echo "spin-off:  $SPINOFF_REF $(git -C "$WORK/src/spinoff-git" rev-parse --short=12 HEAD)"
echo "spin-move: $SPIN_MOVE_REF $(git -C "$WORK/src/spin-move-git" rev-parse --short=12 HEAD)"
# Each package as its own repository makes it: bin/package --dev stamps an untagged
# road commit with .dev.N.gSHA so local smoke tests work on feature branches too. A
# spin-off release before bin/package existed is built with gem build.
mkdir -p "$WORK/registry/gems"
"$ROAD_ROOT/bin/package" --dev --out "$WORK/registry/gems" > "$WORK/packages/road.txt" 2> /dev/null || fail "bin/package (road)"
if [ -x "$WORK/src/spinoff-git/bin/package" ]; then
  "$WORK/src/spinoff-git/bin/package" --out "$WORK/registry/gems" > "$WORK/packages/spin-off.txt" 2> /dev/null || fail "bin/package (spin-off)"
else
  (cd "$WORK/src/spinoff" && gem build --quiet spinoff.gemspec -o "$WORK/registry/gems/spin-off-$(ruby -e 'load "lib/spinoff/version.rb"; print Spinoff::VERSION').gem" > /dev/null 2>&1)
fi
(cd "$WORK/src/spin-move" && gem build --quiet spin-move.gemspec -o "$WORK/registry/gems/spin-move-$(ruby -e 'load "lib/spin_move/version.rb"; print SpinMove::VERSION').gem" > /dev/null 2>&1) || fail "gem build (spin-move)"
cp "$WORK"/registry/gems/spin-road-*.gem "$WORK/packages/road.gem"
cp "$WORK"/registry/gems/spin-off-*.gem "$WORK/packages/spin-off.gem"
cp "$WORK"/registry/gems/spin-move-*.gem "$WORK/packages/spin-move.gem"
# The packages as a gem server (file://), for Gemfiles that road new writes with --source.
gem generate_index --quiet -d "$WORK/registry" > /dev/null 2>&1 || fail "gem generate_index"
REGISTRY="file://$WORK/registry"
ROAD_VERSION=$(gem spec "$WORK/packages/road.gem" version 2>/dev/null | sed -n 's/^version: //p')
SPINOFF_VERSION=$(gem spec "$WORK/packages/spin-off.gem" version 2>/dev/null | sed -n 's/^version: //p')
SPIN_MOVE_VERSION=$(gem spec "$WORK/packages/spin-move.gem" version 2>/dev/null | sed -n 's/^version: //p')
# Bundles name the exact packages: a bare gem "spin-road" would take an installed release over
# a .dev package.
ROAD_GEM="gem \"spin-road\", \"$ROAD_VERSION\""
SPINOFF_GEM="gem \"spin-off\", \"$SPINOFF_VERSION\""
SPIN_MOVE_GEM="gem \"spin-move\", \"$SPIN_MOVE_VERSION\", require: false"
for gem in road spin-off spin-move; do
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
for file in spin.toml spin-road.rb road.rb road/{cli,server,session,sqlite,sqlite_sessions}.rb; do
  grep -qxF "$file" "$WORK/packages/road.files" || fail "road package lacks $file"
done
if grep -qEv '^(lib/.*|spin[.]toml|(spin-)?road[.]rb|road/.*[.]rb|sig/.*[.]rbs|bin/road|bin/road-build|bin/road-views|examples/starter/.*|examples/delivery/.*|docs/[a-z-]*[.]md|docs/README[.]md|README.md|CHANGELOG.md|LICENSE)$' "$WORK/packages/road.files"; then
  fail "road package carries unexpected files"
fi

# 2. A scratch gem home holding only the two packages; everything else comes from the
#    gems already installed, read-only.
export GEM_HOME="$WORK/gems"
GEM_PATH="$GEM_HOME:$(gem env gempath 2>/dev/null)"
export GEM_PATH
gem install --local --no-document --quiet "$WORK/packages/road.gem" "$WORK/packages/spin-off.gem" "$WORK/packages/spin-move.gem" > /dev/null 2>&1
unset BUNDLE_GEMFILE BUNDLE_PATH BUNDLE_APP_CONFIG RUBYOPT RUBYLIB

# Plain `road` would run the newest release on this machine instead of the .dev package.
mkdir -p "$WORK/bin"
printf '#!/bin/sh\nexec "%s/bin/road" "_%s_" "$@"\n' "$GEM_HOME" "$ROAD_VERSION" > "$WORK/bin/road"
chmod +x "$WORK/bin/road"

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
