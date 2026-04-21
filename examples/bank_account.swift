// Benchmark Results
// ─────────────────────────────────────────────────────
// Environment:
//   Swift: 6.2.4 (swiftlang-6.2.4.1.4)
//   CPU:   Apple M4 Max (16 cores)
//   OS:    macOS (Darwin 25.4.0 arm64)
//
// Results:
//   === Demo 1: 基本操作 ===
//   Initial balance: 1000
//   After deposit 500: 1500
//   After withdraw 300: 1200
//
//   === Demo 2: 並行引き出し（残高1000から800を2回）===
//     [Unsafe版 — リエントランシーの罠]
//     Worker 0: ok, balance=200
//     Worker 1: ok, balance=-600            ← 残高マイナス！
//     Final balance: -600
//
//     [Safe版 — await 後に再チェック]
//     Worker 0: ok, balance=200
//     Worker 1: insufficient, balance=200
//     Final balance: 200
//
//   === Demo 3: 100並行 deposit（各+10、初期残高1000）===
//     Final balance: 2000 (expected: 2000)
//     Consistent: true
// ─────────────────────────────────────────────────────

import Foundation

// --- Bank Account (Actor) ---

actor BankAccount {
    var balance: Int

    init(balance: Int) {
        self.balance = balance
    }

    func deposit(_ amount: Int) -> Int {
        balance += amount
        return balance
    }

    func withdraw(_ amount: Int) async -> (success: Bool, balance: Int) {
        guard balance >= amount else {
            return (false, balance)
        }

        // 擬似的な I/O（ログ書き込み等）
        // ⚠️ ここで suspend → 別のタスクが actor に入れる（リエントランシー）
        try? await Task.sleep(for: .milliseconds(10))

        // ← guard の時点の前提（balance >= amount）がもう成り立たない可能性
        balance -= amount
        return (true, balance)
    }

    func getBalance() -> Int {
        balance
    }
}

// --- Safe版: await 後に再チェック ---

actor SafeBankAccount {
    var balance: Int

    init(balance: Int) {
        self.balance = balance
    }

    func withdraw(_ amount: Int) async -> (success: Bool, balance: Int) {
        guard balance >= amount else {
            return (false, balance)
        }

        try? await Task.sleep(for: .milliseconds(10))

        // ⚠️ await 後に再チェック（開発者が意識的に書く必要がある）
        guard balance >= amount else {
            return (false, balance)
        }

        balance -= amount
        return (true, balance)
    }

    func getBalance() -> Int {
        balance
    }
}

@main
struct Main {
    static func main() async {
        // --- Demo 1: 基本操作 ---

        print("=== Demo 1: 基本操作 ===")
        let account1 = BankAccount(balance: 1000)
        print("Initial balance: \(await account1.getBalance())")

        let b1 = await account1.deposit(500)
        print("After deposit 500: \(b1)")

        let (_, b2) = await account1.withdraw(300)
        print("After withdraw 300: \(b2)")
        print()

        // --- Demo 2: リエントランシーの罠 ---

        print("=== Demo 2: 並行引き出し（残高1000から800を2回）===")

        print("\n  [Unsafe版 — リエントランシーの罠]")
        let unsafeAccount = BankAccount(balance: 1000)

        await withTaskGroup(of: (Int, Bool, Int).self) { group in
            for i in 0..<2 {
                group.addTask {
                    let (success, balance) = await unsafeAccount.withdraw(800)
                    return (i, success, balance)
                }
            }
            for await (id, success, balance) in group {
                print("  Worker \(id): \(success ? "ok" : "insufficient"), balance=\(balance)")
            }
        }
        let unsafeBalance = await unsafeAccount.getBalance()
        print("  Final balance: \(unsafeBalance) ← 負になりうる！")

        print("\n  [Safe版 — await 後に再チェック]")
        let safeAccount = SafeBankAccount(balance: 1000)

        await withTaskGroup(of: (Int, Bool, Int).self) { group in
            for i in 0..<2 {
                group.addTask {
                    let (success, balance) = await safeAccount.withdraw(800)
                    return (i, success, balance)
                }
            }
            for await (id, success, balance) in group {
                print("  Worker \(id): \(success ? "ok" : "insufficient"), balance=\(balance)")
            }
        }
        let safeBalance = await safeAccount.getBalance()
        print("  Final balance: \(safeBalance)")
        print()

        // --- Demo 3: 大量並行アクセス ---

        print("=== Demo 3: 100並行 deposit（各+10、初期残高1000）===")
        let account3 = BankAccount(balance: 1000)

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask {
                    _ = await account3.deposit(10)
                }
            }
        }

        let final3 = await account3.getBalance()
        print("  Final balance: \(final3) (expected: 2000)")
        print("  Consistent: \(final3 == 2000)")
    }
}
