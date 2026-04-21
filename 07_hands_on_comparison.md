# 実装比較 — 並行URLフェッチャーで見る Ractor vs Swift Actor の使い心地

## お題

「N個のURLを並行フェッチして結果を集約する」という、並行処理の最も基本的なパターン。
sleep でネットワーク遅延をシミュレート（0.5〜1.5秒/リクエスト）し、
外部依存なしで再現可能にしている。

ソースコード: [`concurrent_fetch.rb`](./examples/concurrent_fetch.rb) / [`concurrent_fetch.swift`](./examples/concurrent_fetch.swift)

---

## ベンチマーク結果

```
Environment:
  CPU:   Apple M4 Max (16 cores)
  OS:    macOS (Darwin 25.4.0 arm64)
  Ruby:  4.1.0dev (2026-04-21 master 9dd446f18e) +PRISM
  Swift: 6.2.4 (swiftlang-6.2.4.1.4)

URLs: 5 (simulated 0.5–1.5s delay each)

Ruby:
                   user     system      total        real
  sequential   0.000144   0.000071   0.000215 (  4.450s)
  ractor       0.000774   0.000943   0.001717 (  1.473s)  ← 3.0x

Swift:
  sequential     3.808s
  concurrent     1.413s                                    ← 2.7x
```

どちらも concurrent 版は「最も遅い1タスク」の時間に収束する。
sleep ベースの I/O シミュレーションなので CPU コア数の影響はなく、
純粋に並行度の効果を測定している。

---

## コード比較

### 並行部分の核心

**Ractor (Port)** — 配管を自分で繋ぐ

```ruby
def ractor_fetch(urls)
  result_port = Ractor::Port.new                  # ① ポートを作る

  urls.each do |url|
    Ractor.new(url, result_port) do |url, port|
      port << fake_fetch(url)                     # ② ポートに送る
    end
  end

  urls.size.times.map { result_port.receive }     # ③ ポートから受け取る
end
```

**Swift (TaskGroup)** — 蛇口をひねるだけ

```swift
func concurrentFetch(_ urls: [String]) async -> [FetchResult] {
    await withTaskGroup(of: FetchResult.self) { group in
        for url in urls {
            group.addTask { await fakeFetch(url) }   // 投げるだけ
        }
        var results: [FetchResult] = []
        for await result in group {                  // 結果は for-await で流れてくる
            results.append(result)
        }
        return results
    }
}
```

### 行数

| | 関数定義 | 並行制御に使う行 |
|---|---|---|
| Ractor | 10行 | Port 作成 + send + receive × N |
| Swift | 10行 | addTask + for await |

行数は同等。**違いは「何を書くか」**。

---

## 観点別の比較

### 1. 結果の集め方

| | Ractor | Swift |
|---|---|---|
| **仕組み** | `Port.new` → `port.receive` を N 回 | `TaskGroup` + `for await` |
| **順序** | 完了順（先に届いたものから） | 完了順（同じ） |
| **型** | 動的型（メッセージの型は実行時に確認） | `FetchResult`（コンパイル時に保証） |

Ractor は「N回 receive する」ことを自分で数える必要がある。
Swift は TaskGroup がスコープ終了時に全タスクの完了を保証する。

### 2. エラー処理

| | Ractor | Swift |
|---|---|---|
| **子タスクで例外** | Ractor が abort → `Ractor::RemoteError` | `throws` が TaskGroup に伝搬 |
| **部分失敗** | どの Ractor かは `RemoteError#ractor` で判別 | `group.next()` で個別に処理可能 |
| **他タスクへの影響** | 他の Ractor は走り続ける | TaskGroup が残りを自動キャンセル |
| **呼び出し側** | `begin/rescue` で手動キャッチ | `try await` で自然にキャッチ |

**もし Ractor でエラーハンドリングを入れるなら:**

```ruby
result_port = Ractor::Port.new

urls.each do |url|
  Ractor.new(url, result_port) do |url, port|
    result = fake_fetch(url)
    port << [:ok, result]
  rescue => e
    port << [:error, url, e.message]
  end
end

urls.size.times.map do
  case result_port.receive
  in [:ok, result]
    result
  in [:error, url, msg]
    warn "Failed: #{url} — #{msg}"
    nil
  end
end
```

**Swift の場合:**

```swift
try await withThrowingTaskGroup(of: FetchResult.self) { group in
    for url in urls {
        group.addTask { try await fakeFetch(url) }
    }
    for try await result in group {
        results.append(result)
    }
}
// ← 1つでも失敗すれば残りは自動キャンセル、エラーはここで catch
```

エラーの種類分けを手動で設計する（Ractor）か、型システムに任せる（Swift）かの違い。

### 3. 型安全性

```ruby
port << { url: url, status: 200, time: delay }
# typo しても実行時まで気づかない
# port << { url: url, staus: 200, time: delay }  ← 動いてしまう
```

```swift
return FetchResult(url: url, status: 200, time: delay)
// 型が合わなければコンパイルエラー
// FetchResult(url: url, staus: 200, time: delay)  ← コンパイル時に弾かれる
```

### 4. データ転送

| | Ractor | Swift |
|---|---|---|
| **引数** | `Ractor.new(url, port)` → 内部で send（copy/move） | クロージャがキャプチャ（Sendable チェック） |
| **結果** | `port << hash` → deep copy | `FetchResult` は値型 → コピー |
| **制御** | 開発者が `move: true` 等で明示指定可能 | コンパイラが自動判定 |

Ractor の引数渡しは一見普通のブロック引数だが、内部では `send`/`receive` で転送されている（notes/05 参照）。

### 5. タスクのライフサイクル

| | Ractor | Swift |
|---|---|---|
| **スコープ** | なし（GC されるまで生存） | TaskGroup スコープ内で完結 |
| **キャンセル** | なし | `group.cancelAll()` / 自動キャンセル |
| **完了待ち** | `receive` を N 回呼ぶ / `Ractor#join` | スコープ終了時に自動で全待ち |

Swift の TaskGroup は「スコープを抜けた時点で全タスクが終了している」ことを構造的に保証する。Ractor にはこの仕組みがない。

---

## 設計思想の対比

### 比喩: 配管工 vs 水道

- **Ractor = 配管工**: パイプ（Port）を自分で繋ぐ。見えるから安心、でも手間がかかる
- **Swift = 水道**: 蛇口をひねれば水が出る。便利だけど中は見えない

これは notes/05 の「手紙 vs 電話」と同じ構造:

| 観点 | Ractor | Swift |
|---|---|---|
| 通信 | 手紙（send/receive が明示的） | 電話（await で透過的） |
| 結果収集 | 配管（Port を自分で設計） | 水道（TaskGroup が管理） |
| エラー | 手動仕分け（メッセージに含める） | 自動伝搬（throws/try） |

### 明示性 vs 利便性のトレードオフ

**Ractor の明示性が活きるケース:**
- パイプライン処理（reader → parser → writer）
- fire-and-forget（応答を待たない通知）
- 転送モードの明示的制御（copy vs move）
- デバッグ時のデータフロー追跡

**Swift の利便性が活きるケース:**
- request-response パターン（大半のユースケース）
- エラーハンドリング
- 既存コードへの並行処理の追加（class → actor）
- IDE支援（補完、型推論、リファクタリング）

---

## 実装比較 2: 銀行口座 — リエントランシーの差が出るお題

ソースコード: [`bank_account.rb`](./examples/bank_account.rb) / [`bank_account.swift`](./examples/bank_account.swift)

URLフェッチャーは stateless な並行実行だったので両者の差が出にくかった。
**状態を持つ Actor** にすると、設計の違いが鮮明になる。

### 3つのデモの概要

| Demo | 操作 | 目的 |
|---|---|---|
| **Demo 1: 基本操作** | 残高1000 → deposit 500 → withdraw 300 | 両言語の API の見た目を比較 |
| **Demo 2: 並行引き出し** | 残高1000に対し、2タスクが同時に800を引き出す | リエントランシーの差を実証 |
| **Demo 3: 100並行 deposit** | 100タスクが同時に +10（初期1000 → 期待値2000） | await を挟まない操作の安全性を確認 |

- **Demo 1** は動作確認。両言語とも同じ結果
- **Demo 2** が発表のハイライト。同じロジックなのに結果が異なる
- **Demo 3** は「await を挟まなければ Swift も安全」という対照実験

### Demo 2 の詳細: 残高1000から800を2つのタスクが同時に引き出す

2タスクの合計は1600。残高1000では足りないので、片方は拒否されるべき。

```
タスクA: 「残高1000 >= 800 だから引き出せる」 → I/O待ち → balance -= 800
タスクB: 「残高1000 >= 800 だから引き出せる」 → I/O待ち → balance -= 800
```

問題は「残高チェック」と「引き出し」の間に I/O 待ち（sleep）が入ること。
この間に別のタスクが割り込めるかどうかで結果が変わる。

**Ractor (Port):**
```
Worker 0: ok, balance=200
Worker 1: insufficient, balance=200   ← 正しく拒否
```

**Swift Actor (Unsafe版):**
```
Worker 0: ok, balance=200
Worker 1: ok, balance=-600            ← 残高マイナス！
```

### なぜ差が出るか

**Ractor** — `port.receive` から次の `port.receive` まで、他のメッセージは処理されない:

```ruby
case request_port.receive
in [:withdraw, amount, reply_port]
  if balance >= amount
    sleep(0.01)       # ← この間も他のリクエストは入ってこない
    balance -= amount
    reply_port << [:ok, balance]
  end
end
```

**Swift Actor** — `await` で suspend すると別のタスクが actor に入れる（リエントランシー）:

```swift
func withdraw(_ amount: Int) async -> (Bool, Int) {
    guard balance >= amount else { return (false, balance) }  // ① 残高チェック OK
    try? await Task.sleep(for: .milliseconds(10))             // ② suspend！
    // ← 別タスクがここで actor に入り、balance を変更しうる
    balance -= amount                                          // ③ 前提が崩れている
    return (true, balance)
}
```

### 前提: Swift Actor はデータ競合を完全に防ぐ

まず強調すべきは、**Swift Actor はデータ競合（data race）を起こさない**ということ。
2つのタスクが同時に `balance` を読み書きすることはコンパイラが構造的に禁止している。

上の例で起きているのはデータ競合ではなく、**リエントランシーによる論理的な不整合**。
`await` で suspend した間に別のタスクが**直列に**（同時ではなく順番に）actor に入るため、
`guard` 時点の前提が崩れるという問題。

### Swift での対策

Swift にはリエントランシーに対処する手段がちゃんとある:

**1. await 後に再チェック（最も一般的）:**

```swift
func withdraw(_ amount: Int) async -> (Bool, Int) {
    guard balance >= amount else { return (false, balance) }
    try? await Task.sleep(for: .milliseconds(10))
    guard balance >= amount else { return (false, balance) }  // ← await 後に再チェック
    balance -= amount
    return (true, balance)
}
```

**2. await を挟まない設計にする（同期メソッド）:**

```swift
actor BankAccount {
    func withdraw(_ amount: Int) -> (Bool, Int) {  // async でなければリエントランシーは起きない
        guard balance >= amount else { return (false, balance) }
        balance -= amount
        return (true, balance)
    }
}
```

**3. トランザクション的にまとめる:**

状態チェックと状態変更を1つの同期的なブロックにまとめれば、
`await` を挟まないので割り込まれない。非同期処理（ログ書き込み等）は
状態変更の後に行う設計にすれば安全。

### 重要な整理: 何が自動で何が手動か

| | Swift Actor | Ractor |
|---|---|---|
| **データ競合の防止** | **コンパイラが自動保証** | 構造的に保証（隔離） |
| **await を挟まない操作の整合性** | **自動保証** | 自動保証 |
| **await を挟む操作の整合性** | 開発者が対処（再チェック等） | **自動保証**（receive 間は排他） |
| **デッドロック防止** | **構造的に防止**（リエントランシーにより） | 開発者が対処 |

Swift Actor のリエントランシーは「欠陥」ではなく**設計上の選択**。
リエントランシーがあるからこそデッドロックが起きにくく、
リエントランシーがないからこそ Ractor は状態一貫性をデフォルトで保証できる。

### 観点別の比較

| | Ractor | Swift Actor |
|---|---|---|
| **安全性のデフォルト** | 状態一貫性がデフォルトで保証 | データ競合防止がデフォルトで保証 |
| **開発者が対処するもの** | デッドロック（止まるリスク） | リエントランシー（await 後の前提崩れ） |
| **対処の方法** | 通信パターンの設計 | await 後の再チェック / 同期メソッド化 |
| **100並行 deposit** | 2000（正確） | 2000（正確 — await を挟まないので安全） |

### 発表での使い方

1. 「Swift のほうが楽じゃん」 — URLフェッチャーで見せる
2. 銀行口座 — 状態を持つケースに変える
3. リエントランシーの挙動 — Swift Actor で残高マイナスを実演
4. 「でも Swift はちゃんと対処できる」 — 再チェック / 同期メソッド化
5. Ractor は逆にデフォルトで安全だがデッドロックリスクがある
6. **「どちらも安全。守り方が違うだけ」**

ポイントは Swift を「危険な言語」として見せるのではなく、
**同じ「並行状態管理」に対して異なるデフォルトを選んだ**ことを示すこと。

---

## まとめ

### 2つのお題で見えたこと

| お題 | 差が出た点 | 結論 |
|---|---|---|
| URLフェッチャー | コード量、エラー処理、型安全性 | Swift のほうが楽（構造化並行性） |
| 銀行口座 | リエントランシー、状態一貫性 | デフォルトの安全性が異なる |

### スライド構成案

```
1. 「同じ問題を解こう」 — 並行URLフェッチャーの紹介
2. Ruby版（Ractor + Port） — コードを見せながら説明
3. Swift版（TaskGroup） — 同じことを Swift で
4. 並べてみる — 使い心地の差
5. ベンチマーク — 性能は同等、違うのは書き味
6. 銀行口座 — 状態を持つケースに変える
7. リエントランシーの挙動 — Swift Actor で残高マイナスを実演
8. Swift の対処法 — 再チェック / 同期メソッド化（ちゃんと制御できる）
9. Ractor はデフォルトで安全だがデッドロックリスクがある
10. 「どちらも安全。守り方が違うだけ」
```

### キーメッセージ

> **同じ速度が出る。同じ問題が解ける。どちらも安全。**
> **違うのは「何をデフォルトで守り、何を開発者に委ねるか」。**
>
> Swift Actor はデータ競合をコンパイル時に完全防止する。
> リエントランシーには再チェックや同期メソッド化で対処できる。
>
> Ractor は receive 間の状態一貫性をデフォルトで保証する。
> デッドロックには通信パターンの設計で対処する。
>
> **同じ「並行状態管理」に対して、異なるデフォルトを選んだ。**
> これは Ruby と Swift の型システム・実行モデルの違いに根ざしている。
