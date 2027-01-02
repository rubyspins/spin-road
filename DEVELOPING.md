# Developing Spin Road

| Path | What it is |
| --- | --- |
| `lib/road.rb` | Router, requests, responses and helpers. `Road.serve` answers natively, `Road.call(env)` for Rack |
| `lib/road/server.rb`, `transport.rb` | The HTTP/1.1 server and its sockets: epoll or kqueue natively, nio4r or `IO.select` on CRuby |
| `lib/road/*.rb` | Parts an app requires by name, and the `road` command |
| `sig/` | RBS signatures, which native builds use |
| `probes/` | One check per feature. Its output on CRuby and natively must match byte for byte |
| `examples/` | The starter that `road new` copies, the guide's app, an outbox, and the app for the package checks |

## Set up

You need Ruby 3.4 or newer, a C toolchain, and the SQLite and OpenSSL development headers.

```sh
bundle install
git clone https://github.com/rubyspins/spinel ../spinel
git -C ../spinel checkout "$(ruby -Ilib -e 'require "road/version"; print Road::SPINEL')"
make -C ../spinel deps && make -C ../spinel
```

`SPINEL_ROOT` names another checkout. Only the commit in `Road::SPINEL` is accepted.

## Make a change

1. Add a probe beside the feature, with its expected output in `probes/expected/`.
2. Keep every `require` in compiled code literal.
3. Update the guides, and add a line under Unreleased in [CHANGELOG.md](CHANGELOG.md).
4. Run the checks:

| Command | What it checks |
| --- | --- |
| `bin/lint` | Style, with [spin-lint](https://github.com/rubyspins/spin-lint). `-a` fixes what it safely can. The todo files only shrink |
| `bin/docs-check` | Links, headings and Ruby code in the docs |
| `bin/probe --ruby-only` | Every probe on CRuby. Quick, and needs no compiler. `--record` rewrites the expected output: review that like code |
| `bin/probe` | Every probe on CRuby and natively. Logs and programs are in `build/` |
| `bin/probe --rbs` | The same, compiled with the signatures checked |
| `bundle exec ruby probes/acceptance/native_check.rb` | `road server --check-native` |

`PROBE_JOBS` sets how many programs compile at a time. To run one probe by itself:

```sh
ruby probes/road/probe.rb > build/road-ruby.txt
$SPINEL_ROOT/bin/spinel --strict-require probes/road/probe.rb -o build/road-probe
build/road-probe | diff build/road-ruby.txt -
```

CI runs all of them on Linux. Run them on macOS yourself before a merge.

`rdoc --server` previews the API reference at http://localhost:4000. It needs RDoc 8.1 or newer.

## Versioning and releases

Road follows [Semantic Versioning](https://semver.org). Before 1.0.0, a minor release may break the API.

1. Run the package checks. They build the gems and use only those: `bin/installed-pair`, `bin/starter-check`, `bin/cli-check`,
   `bin/getting-started-check` and `bin/guide-check`. The last two run the commands of the guides.
2. On a branch, `bin/release 0.3.0` moves Unreleased under the new version and updates every file that names it.
3. After the merge, `bin/release --tag` on `main` pushes the tag. The Release workflow publishes the gem and the GitHub
   release. Never `gem push` by hand.

**A new Spinoff minor:** Road supports one at a time. Move `Road::SPINOFF` and the `tag:` in the Gemfile, run
`bundle update spin-off`, then fix what `bin/spinoff-check` lists.

**A new compiler:** move `Road::SPINEL` and say so in the changelog. Fixes that Road needs go into
[our fork](https://github.com/rubyspins/spinel) first, then upstream. `bin/probe --edge` tries upstream `master` in a second
checkout (`SPINEL_EDGE_ROOT`, default `../spinel-edge`). It is a warning, not a gate.

**[spin-index](https://github.com/matz/spin-index):** `probes/spin_index/` has a program for an app with only `spin-road`, and one
that adds `spin-off`.

### Refusals that shaped the API

Spinel refuses Ruby that it can't resolve ahead of time:

| Shape | Who uses it |
| --- | --- |
| `instance_eval(&stored_block)` | Sinatra routes, Cuba, Syro |
| `define_method(name, &block)` with a block that isn't a literal | Sinatra, Roda plugins |
| `Class.new(parent)` with `const_set` | Roda's request and response classes |
| `DelegateClass(...)` as a superclass | Rack, Sinatra |
| `binding` | Tilt, `ERB#result`, `Rack::Builder` |

Road uses class methods called from blocks in the class body, blocks stored and run with `call(*captures)`, and an exception
that carries the answer (`Road::Halt`).
