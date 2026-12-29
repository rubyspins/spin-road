# frozen_string_literal: true

# Road follows Semantic Versioning (https://semver.org): MAJOR for breaking changes to
# the app-facing API (routes, Request, Response, Road::Server, Road::SQLite), MINOR for
# compatible features, PATCH for fixes. Before 1.0.0, MINOR may break. Record each
# release in CHANGELOG.md and cut it with bin/release, which tags vX.Y.Z.
class Road
  VERSION = "0.18.0"
  # The spin-off releases road/sqlite supports: the minor this release is tested with
  # (bin/spinoff-check).
  SPINOFF = "~> 0.16.0"
  # The spin-move releases generated apps include in their Gemfile (loaded on demand).
  SPIN_MOVE = "~> 0.1.0"
  # The Spinel revision and trusted repository this release is verified on: road setup
  # fetches only from SPINEL_REPO and verifies HEAD == SPINEL before building; bin/probe
  # tests against it and bin/road-build refuses any other.
  SPINEL = "d0ddee02acedd7c8eaea8c92972eb08f9f7025d0"
  SPINEL_REPO = "https://github.com/rubyspins/spinel.git"
end
