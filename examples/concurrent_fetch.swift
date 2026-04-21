// Benchmark Results
// ─────────────────────────────────────────────────────
// Environment:
//   Swift: 6.2.4 (swiftlang-6.2.4.1.4)
//   CPU:   Apple M4 Max (16 cores)
//   OS:    macOS (Darwin 25.4.0 arm64)
//
// Results (5 URLs, simulated 0.5–1.5s delay each):
//   sequential     3.808s
//   concurrent     1.413s
//
// Speedup: ~2.7x (sequential / concurrent)
// ─────────────────────────────────────────────────────

import Foundation

struct FetchResult: Sendable {
    let url: String
    let status: Int
    let time: Double
}

// ネットワーク遅延をシミュレート（0.5〜1.5秒）
func fakeFetch(_ url: String) async -> FetchResult {
    let delay = 0.5 + Double.random(in: 0..<1)
    try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
    return FetchResult(url: url, status: 200, time: (delay * 1000).rounded() / 1000)
}

// --- Sequential ---

func sequentialFetch(_ urls: [String]) async -> [FetchResult] {
    var results: [FetchResult] = []
    for url in urls {
        results.append(await fakeFetch(url))
    }
    return results
}

// --- Concurrent (TaskGroup) ---

func concurrentFetch(_ urls: [String]) async -> [FetchResult] {
    await withTaskGroup(of: FetchResult.self) { group in
        for url in urls {
            group.addTask { await fakeFetch(url) }
        }
        var results: [FetchResult] = []
        for await result in group {
            results.append(result)
        }
        return results
    }
}

@main
struct Main {
    static func main() async {
        let urls = [
            "https://example.com/api/1",
            "https://example.com/api/2",
            "https://example.com/api/3",
            "https://example.com/api/4",
            "https://example.com/api/5",
        ]

        print("Swift (simulated fetch)")
        print("URLs: \(urls.count)\n")

        let start1 = ContinuousClock.now
        _ = await sequentialFetch(urls)
        let seq = ContinuousClock.now - start1

        let start2 = ContinuousClock.now
        _ = await concurrentFetch(urls)
        let con = ContinuousClock.now - start2

        print("sequential     \(seq)")
        print("concurrent     \(con)")

        print("\n--- Results (concurrent) ---")
        let results = await concurrentFetch(urls)
        for r in results {
            print("  \(r.url) => \(r.status) (\(r.time)s)")
        }
    }
}
