# Spinel compiles every string literal frozen. The road commands start an app's Ruby the same
# way, so changing a literal raises FrozenError there too and not first in the native build.
# CRuby only, never required by an app.
class Road
  module FrozenLiterals
    OPTION = "--enable-frozen-string-literal"

    # env with the option in RUBYOPT. It goes first: Ruby obeys the last one, so your own wins.
    def self.env(env) = env.merge("RUBYOPT" => "#{OPTION} #{env["RUBYOPT"]}".strip)
  end
end
