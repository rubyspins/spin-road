source "https://rubygems.org"

gemspec # road itself

# road/sqlite's connection, at the release apps are told to use (docs/getting-started.md);
# bin/installed-pair checks the built pair outside this tree.
gem "spin-off", git: "https://github.com/rubyspins/spinoff.git", tag: "v0.17.4"

gem "bcrypt", "3.1.22" # road/bcrypt
gem "csv" # docs/recipes.md; a bundled gem since Ruby 3.4
gem "fiddle", "1.1.8" # OpenSSL 3.2+ Argon2id on CRuby 4.0+ (default gem on 3.3/3.4)
gem "rack", "3.2.9"
gem "sqlite3", "2.10.2"

# What road generate password-reset adds to an app
gem "spin-jobs", "~> 0.4.1", require: false
gem "spin-mail", "~> 0.1.1", require: false
gem "spin-totp", "~> 0.1.1", require: false

# bin/lint
group :lint do
  gem "spin-lint", "~> 0.1", require: false
end
