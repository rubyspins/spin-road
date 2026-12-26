# frozen_string_literal: true

# Road follows Semantic Versioning (https://semver.org): MAJOR for breaking changes to
# the app-facing API (routes, Request, Response, Road::Server, Road::SQLite), MINOR for
# compatible features, PATCH for fixes. Before 1.0.0, MINOR may break. Record each
# release in CHANGELOG.md and cut it with bin/release, which tags vX.Y.Z.
class Road
  VERSION = "0.12.4"
  # The spin-off releases road/sqlite supports: the minor this release is tested with
  # (bin/spinoff-check).
  SPINOFF = "~> 0.14.0"
  # The Spinel revision and trusted repository this release is verified on: road setup
  # fetches only from SPINEL_REPO and verifies HEAD == SPINEL before building; bin/probe
  # tests against it and bin/road-build refuses any other.
  SPINEL = "7783a8c658624987a17529aa9d43abe7e44e7f15"
  SPINEL_REPO = "https://github.com/rubyspins/spinel.git"
end
