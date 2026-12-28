# Parity probe for road/i18n: compiled translations, CLDR plurals for English (en),
# Japanese (ja) and Ukrainian (uk), single-pass interpolation safety, locale fallback,
# Accept-Language negotiation, and missing key/variable refusals.
require_relative "../../lib/road"
require_relative "../../lib/road/i18n"
require_relative "../../lib/road/testing"

# Compiled shape emitted by `road i18n` (plain Ruby hashes, compiles natively).
module ProbeLocales
  DATA = {
    "en" => {
      "cart.items" => { "one" => "%{count} item", "other" => "%{count} items", "zero" => "no items" }.freeze,
      "greeting" => "Hello, %{name}!",
      "only_en" => "English fallback",
      "pair" => "%{a} and %{b}"
    }.freeze,
    "ja" => {
      "cart.items" => { "other" => "%{count}点" }.freeze,
      "greeting" => "こんにちは、%{name}さん！"
    }.freeze,
    "uk" => {
      "cart.items" => {
        "few" => "%{count} товари",
        "many" => "%{count} товарів",
        "one" => "%{count} товар",
        "other" => "%{count} товару"
      }.freeze,
      "greeting" => "Привіт, %{name}!"
    }.freeze
  }.freeze
end

class I18nApp < Road
  translations ProbeLocales, default: "en"

  before do
    al = header("accept-language")
    self.locale = Road::I18n.from_accept_language(al, i18n.locales, i18n.default_locale) if al
  end

  get "/cart" do
    n = (query["n"] || "0").to_i
    text "#{locale}: #{t("cart.items", count: n)}"
  end

  get "/greet" do
    text t("greeting", name: query["name"] || "world")
  end

  get "/fallback" do
    text t("only_en")
  end
end

# 1. Direct CLDR plural checks for en, ja, uk
[0, 1, 2, 5, 21].each do |n|
  puts "en #{n}: #{I18nApp.t("cart.items", locale: "en", count: n)}"
end
[0, 1, 2, 5].each do |n|
  puts "ja #{n}: #{I18nApp.t("cart.items", locale: "ja", count: n)}"
end
[0, 1, 2, 3, 4, 5, 11, 12, 14, 21, 22, 25, 101, 111].each do |n|
  puts "uk #{n}: #{I18nApp.t("cart.items", locale: "uk", count: n)}"
end
puts "uk 1.5: #{I18nApp.t("cart.items", locale: "uk", count: 1.5)}"
puts "uk-UA 2: #{I18nApp.t("cart.items", locale: "uk-UA", count: 2)}"

# 2. Single-pass interpolation (hostile %{b} inside a is NOT re-expanded)
puts "hostile interp: #{I18nApp.t("pair", a: "%{b}", b: "SECRET")}"
puts "html escaped: #{Road.h(I18nApp.t("greeting", name: "<script>"))}"
puts "default option: #{I18nApp.t("missing.key", default: "Fallback %{x}", x: "ok")}"

# 3. HTTP Accept-Language + per-request locale isolation
client = Road::Testing::Client.new(I18nApp)
[
  ["default", nil, "/cart?n=2"],
  ["uk-UA", "uk-UA,uk;q=0.9,en;q=0.5", "/cart?n=3"],
  ["ja preferred", "en;q=0.5, ja;q=0.9", "/cart?n=4"],
  ["uk q=0 falls to ja", "uk;q=0, ja;q=0.8", "/greet?name=Ada"],
  ["malformed falls to en", ";;;bad, uk;q=9", "/cart?n=1"],
  ["missing key in ja falls back to en", "ja", "/fallback"],
  ["request without header stays default", nil, "/greet?name=Grace"]
].each do |label, al, url|
  hdrs = al ? { "Accept-Language" => al } : {}
  res = client.request("GET", url, headers: hdrs)
  puts "http #{label}: #{res.status} #{res.body}"
end

# 4. Refusals
[
  ["missing key", -> { I18nApp.t("nope") }],
  ["missing count", -> { I18nApp.t("cart.items") }],
  ["missing var", -> { I18nApp.t("greeting") }]
].each do |label, fn|
  fn.call
  puts "#{label}: UNEXPECTED PASS"
rescue StandardError => e
  puts "#{label}: #{e.class.name}: #{e.message}"
end
