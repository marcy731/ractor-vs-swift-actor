# Benchmark Results
# ─────────────────────────────────────────────────────
# Environment:
#   Ruby:  4.1.0dev (2026-04-21 master 9dd446f18e) +PRISM
#   CPU:   Apple M4 Max (16 cores)
#   OS:    macOS (Darwin 25.4.0 arm64)
#
# Results (5 URLs, simulated 0.5–1.5s delay each):
#                    user     system      total        real
#   sequential   0.000144   0.000071   0.000215 (  4.450s)
#   ractor       0.000774   0.000943   0.001717 (  1.473s)
#
# Speedup: ~3.0x (sequential / ractor)
# ─────────────────────────────────────────────────────

URLS = [
  "https://example.com/api/1",
  "https://example.com/api/2",
  "https://example.com/api/3",
  "https://example.com/api/4",
  "https://example.com/api/5",
].freeze

# ネットワーク遅延をシミュレート（0.5〜1.5秒）
def fake_fetch(url)
  delay = 0.5 + rand
  sleep(delay)
  { url: url, status: 200, time: delay.round(3) }
end

# --- Sequential ---

def sequential_fetch(urls)
  urls.map { |url| fake_fetch(url) }
end

# --- Ractor (Port) ---

def ractor_fetch(urls)
  result_port = Ractor::Port.new

  urls.each do |url|
    Ractor.new(url, result_port) do |url, port|
      delay = 0.5 + rand
      sleep(delay)
      port << { url: url, status: 200, time: delay.round(3) }
    end
  end

  urls.size.times.map { result_port.receive }
end

# --- Benchmark ---

require "benchmark"

puts "Ruby #{RUBY_VERSION}"
puts "URLs: #{URLS.size}"
puts

Benchmark.bm(12) do |x|
  x.report("sequential") { sequential_fetch(URLS) }
  x.report("ractor")     { ractor_fetch(URLS) }
end

puts "\n--- Results (Ractor) ---"
ractor_fetch(URLS).each do |r|
  puts "  #{r[:url]} => #{r[:status]} (#{r[:time]}s)"
end
