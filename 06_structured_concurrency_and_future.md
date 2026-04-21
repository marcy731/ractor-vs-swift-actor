# 構造化並行性とRubyの未来

## 本質

Swift は actor + async/await + structured concurrency の**3層構造**で並行処理を統合している。
Ruby は Ractor + Thread + Fiber が**独立した3つの仕組み**として存在し、統合されていない。

この章では Swift が持っていて Ruby に欠けているものを整理し、
Rubyの並行処理がどこに向かいうるかを考察する。

---

## 1. Swiftの構造化並行性（Structured Concurrency）

### 3層アーキテクチャ

```
┌──────────────────────────────┐
│  Structured Concurrency      │  ← タスクのライフサイクル管理
│  (TaskGroup, async let)      │
├──────────────────────────────┤
│  async/await                 │  ← 非同期処理の構文
│  (Task, continuation)        │
├──────────────────────────────┤
│  Actor                       │  ← 状態の隔離
│  (serial executor, Sendable) │
└──────────────────────────────┘
```

各層の役割:
- **Actor**: データ競合を防ぐ（状態の保護）
- **async/await**: 非同期処理を同期的に書ける（構文の簡潔さ）
- **Structured Concurrency**: タスクの生存期間を管理する（リソースの安全性）

### TaskGroup — スコープ付き並行実行

```swift
try await withThrowingTaskGroup(of: Data.self) { group in
    for url in urls {
        group.addTask {
            try await fetch(url)
        }
    }
    // このスコープを抜ける時、全子タスクの完了が保証される
    for try await data in group {
        process(data)
    }
}
// ← ここに到達した時点で全タスクが終了している
```

**保証されること:**
- 子タスクは親スコープより長生きしない
- スコープ終了時に未完了の子タスクは自動でキャンセル → await
- エラー発生時、他の子タスクも自動キャンセル

### キャンセル伝播

```
親タスク.cancel()
    |
    ├─→ 子タスクA.isCancelled = true
    |       |
    |       ├─→ 孫タスクA1.isCancelled = true
    |       └─→ 孫タスクA2.isCancelled = true
    |
    └─→ 子タスクB.isCancelled = true
            |
            └─→ 孫タスクB1.isCancelled = true
```

- キャンセルは**下方向のみ**伝播（親→子→孫）
- **協調的**: タスク自身がチェックしない限り止まらない
- `Task.checkCancellation()`: キャンセル時に `CancellationError` を throw
- `Task.isCancelled`: bool でチェック（カスタムクリーンアップ用）

### エラー伝播

```swift
try await withThrowingTaskGroup(of: Void.self) { group in
    group.addTask { try await taskA() }  // 成功
    group.addTask { try await taskB() }  // エラーを throw！
    group.addTask { try await taskC() }  // ← 自動キャンセル
    
    for try await _ in group { }
}
// taskB のエラーがここで catch 可能
```

1. 子タスクBがエラーを throw
2. 他の未完了子タスク（C）が自動キャンセル
3. 全子タスクの完了を待つ
4. 最初のエラーが親スコープに伝播

### 優先度の継承とエスカレーション

```
UIタスク (high priority)
    |
    └─ await backgroundTask (low priority)
           |
           └─ 自動的に high priority にエスカレーション
```

- 子タスクは親の優先度を自動継承
- 高優先度タスクが低優先度タスクを `await` → 低い方が自動昇格
- 優先度逆転（priority inversion）を構造的に防止
- `Task.detached` は優先度を継承しない（完全独立）

---

## 2. Rubyの現状 — 3つの独立した仕組み

### Ractor + Thread + Fiber の関係

```
┌─────────────────────────────────┐
│ Ractor (独自GVL)                │
│                                 │
│  ┌──────────────────────┐       │
│  │ Thread 1 (main)      │       │
│  │  ┌────────┐ ┌──────┐ │       │
│  │  │Fiber 1 │ │Fiber 2│ │       │
│  │  └────────┘ └──────┘ │       │
│  └──────────────────────┘       │
│  ┌──────────────────────┐       │
│  │ Thread 2             │       │
│  │  ┌────────┐          │       │
│  │  │Fiber 1 │          │       │
│  │  └────────┘          │       │
│  └──────────────────────┘       │
└─────────────────────────────────┘
```

ソースコードから確認した事実 (`ractor.rb:168-176`):

> "Each ractor has its own main Thread.
>  New threads can be created from inside ractors
>  (and, on CRuby, they share the GVL with other threads of this ractor)."

- **Ractor**: 並列実行の単位（プロセス的隔離）
- **Thread**: Ractor内の並行実行の単位（GVL共有）
- **Fiber**: Thread内の協調的軽量スレッド

### Fiber::Scheduler — 非同期I/Oの仕組み

`scheduler.c` が提供するフック:

```ruby
Fiber.set_scheduler(MyScheduler.new)

# 以下のブロッキング操作が自動的に非同期化される:
# io_wait, io_read, io_write, kernel_sleep,
# process_wait, address_resolve, blocking_operation_wait
```

**Ractorとの統合: なし**

- Fiber::SchedulerはThread単位で設定される
- RactorはFiber::Schedulerを意識しない
- 「Ractor内でFiber::Schedulerを使う」ことは可能だが、統合されていない

### 何が欠けているか

| 機能 | Swift | Ruby |
|---|---|---|
| **タスクの親子関係** | TaskGroup で構造化 | なし（手動join） |
| **スコープ付き並行実行** | withTaskGroup | なし |
| **キャンセル伝播** | 自動（親→子→孫） | なし（Thread#kill は即死） |
| **協調的キャンセル** | Task.isCancelled | なし |
| **エラー収集** | TaskGroup が自動収集 | なし（手動rescue） |
| **優先度継承** | 自動 | なし |
| **優先度エスカレーション** | 自動 | なし |
| **async/await構文** | あり | なし |
| **非同期シーケンス** | AsyncSequence | なし（Enumeratorは同期的） |

---

## 3. Rubyで「もし」構造化並行性があったら

### 仮想的な Ruby async/await + Ractor

```ruby
# 仮想コード — 現在のRubyには存在しない

# async/awaitがあったら
async def fetch_data(url)
  response = await HTTP.get(url)
  response.body
end

# TaskGroupがあったら
results = Ractor.group do |group|
  urls.each do |url|
    group.add { fetch_data(url) }
  end
  # スコープ終了時に全タスクの完了を保証
end

# キャンセルがあったら
task = Ractor.async { long_running_work() }
task.cancel  # 協調的キャンセル信号
```

### 現在のRubyで同等のことをやると

```ruby
# TaskGroup的なパターン（手動実装）
ractors = urls.map do |url|
  Ractor.new(url) do |u|
    response = Net::HTTP.get(URI(u))
    response
  end
end

results = ractors.map do |r|
  r.value  # 各Ractorの完了を待つ
rescue => e
  # エラーハンドリングは手動
  nil
end
# キャンセルの仕組みはない
# 1つが失敗しても他は走り続ける
```

---

## 4. Ractor::Port の意義 — 5年の検討を経た設計判断

> 参考: [笹田耕一「Ractor::Port ― Ractor API 刷新」](https://product.st.inc/entry/2025/06/24/110606)

### 旧APIの根本的問題

`yield`/`take` と `receive_if` が廃止された理由は単なるAPI改善ではない。
**設計上の欠陥**があった:

**問題1: メッセージの識別困難**
```ruby
# 旧API: フィボナッチと階乗の結果が区別できない
fib_r = Ractor.new { Ractor.yield(fib(10)) }
fact_r = Ractor.new { Ractor.yield(fact(10)) }
r, result = Ractor.select(fib_r, fact_r)
# → r で判別可能だが、複雑なパターンでは破綻する
```

**問題2: 受信箱の奪い合い**
ライブラリAとライブラリBが同じRactor内で `Ractor.receive` を呼ぶと、
相手宛のメッセージを横取りしてしまう。単一の受信箱では安全な分離ができない。

### 5年間のChannel案検討と棄却

Go的なChannel（双方向パイプ）が5年間検討されたが、最終的にPortに決定:

| | Channel案 | Port |
|---|---|---|
| **コピー回数** | 2回（送信側→Channel→受信側） | **1回**（送信側→受信Ractor） |
| **生成コスト** | 重い（独立したキュー構造） | **軽い**（Ractor + ID のみ） |
| **アクターモデル** | 逸脱（共有チャネル） | **整合**（メッセージは常にRactorに届く） |
| **実装** | 複雑（双方向同期） | **シンプル**（receiveの同期のみ） |

**棄却の核心的理由**: Channelは「アクターモデルらしくない」。
Portの実体は「送信先Ractor + 一意タグ」に過ぎず、メッセージは最終的にRactorのキューに入る。
これはアクターモデルの「メッセージはアクターに届く」原則を守る設計。

### Portの設計原則

```
送信: だれでもできる（Portはshareable）
受信: 生成者のRactorのみ
```

**After (Port):**
```ruby
port = Ractor::Port.new
r = Ractor.new(port) { |p| p.send(42) }
port.receive  #=> 42
# 利点: ポートを複数作れる、受信箱の奪い合いが起きない
```

### Swift actorとの対比で見るPort

Swift actorではメソッドごとに自動的に「通信路」が分離される（メソッドシグネチャが型安全な通信プロトコル）。
Ractor::Portは、動的型付け言語でこの「通信路の分離」を手動で実現する仕組みとも言える。

| | Swift Actor | Ractor + Port |
|---|---|---|
| **通信路の分離** | メソッドごとに自動 | Port を明示的に作成 |
| **型安全性** | メソッドシグネチャで保証 | 実行時（メッセージの型は any） |
| **受信箱の競合** | 構造的に不可能 | Port で解決 |

### PortとGoのchannelの比較

| | Ractor::Port | Go channel |
|---|---|---|
| **バッファ** | 無制限 | 指定可能（0 = 同期的） |
| **送信者** | 任意のRactor | 任意のgoroutine |
| **受信者** | 作成者のみ | 任意のgoroutine |
| **select** | Ractor.select(ports) | select文 |
| **close** | 作成者のみ | 任意 |
| **バックプレッシャー** | なし | バッファが満杯で送信ブロック |

**重要な違い**: PortはChannelではない。Goのchannelは「共有の通信路」、
Portは「Ractorへの名前付き受信口」。アクターモデルの延長線上にある。

### 残された課題（笹田氏による）

- `Ractor::Port.new` が冗長 → `Ractor.port` への短縮を検討中
- close時のGC処理の仕様
- 複数Ractorへの Port 送信時のセマンティクス
- **experimental warning を外したい** — API刷新はそのための重要なステップ

---

## 5. RBSとRactorの将来的な関係

### 現状: 完全に独立

- `rb_ractor_shareable_p()` は実行時チェック
- RBSの型定義に「shareable」という概念はない
- `# shareable_constant_value: literal` プラグマはあるが、型システムではなくコンパイラ指示

### もしRBSにSendable的な概念が入ったら

```ruby
# 仮想的なRBS拡張
class Article
  # type: shareable  ← 全フィールドがshareable型であることを型チェッカーが検証
  attr_reader title: String   # String(frozen) → shareable
  attr_reader count: Integer  # Integer → shareable
end

class MutableData
  # type: not shareable
  attr_accessor items: Array[String]  # mutable Array → not shareable
end

# 型チェッカーが send 時に検証
r.send(Article.new)      # ✅ OK: shareable型
r.send(MutableData.new)  # ❌ 型エラー: not shareable
```

これは現在のRubyでは実現不可能だが、RBSの発展次第では
**Swiftの Sendable に相当するコンパイル時チェック** が部分的に実現できる可能性がある。

---

## 6. 各言語の並行処理アーキテクチャ全体像

```
                状態隔離    非同期構文    構造化       キャンセル    型安全性
                                        ライフサイクル

Swift           actor       async/await  TaskGroup    cooperative  Sendable
                                                                  (compile)

Go              なし(*)     goroutine    errgroup     context      なし
                            channel      WaitGroup

Erlang/Elixir   process     receive      Supervisor   exit signal  なし
                            (パターン    Tree
                             マッチ)

Ruby            Ractor      Fiber        なし         なし         なし
                            Scheduler                              (runtime)

Rust            Send/Sync   async/await  tokio::      CancelToken  Send/Sync
                (compile)                JoinSet                   (compile)

(*) Go は共有メモリ + mutex が基本。channel はオプション。
```

---

## 7. 発表で使えるポイント

### メインストーリー

```
1. Ractor は「状態隔離」を解決した
   → Swift の actor に相当する層

2. しかし Swift には actor の上に2つの層がある
   → async/await（非同期の構文）
   → Structured Concurrency（タスクのライフサイクル）

3. Ruby には上の2層が欠けている
   → Fiber/Fiber::Scheduler が部分的にカバーするが、Ractorとは統合されていない
   → Thread は構造化されていない（joinを忘れるとorphaned task）

4. 将来の可能性
   → RBSの発展 → Sendable的な型チェック
   → Fiber::Scheduler + Ractor の統合 → async/await的なもの
   → Ractor::Port の発展 → より柔軟な通信
```

### 核心の問い

> **Ractor は actor だが、actor だけでは不十分だった。**
> Swift が示したのは、actor + async/await + structured concurrency の
> 3層が統合されて初めて「安全で使いやすい並行処理」が実現するということ。
> Ruby の次のステップは何か？

### 図で示すと

```
     Swift の世界              Ruby の世界
┌──────────────────┐    ┌──────────────────┐
│ Structured       │    │                  │
│ Concurrency      │    │   ？？？          │  ← 欠けている
│ (TaskGroup)      │    │                  │
├──────────────────┤    ├──────────────────┤
│ async/await      │    │ Fiber::Scheduler │  ← 部分的（Ractorと未統合）
│ (Task)           │    │ (非同期I/O)      │
├──────────────────┤    ├──────────────────┤
│ Actor            │    │ Ractor           │  ← ここは対応している
│ (isolation)      │    │ (isolation)      │
└──────────────────┘    └──────────────────┘
```

### 締めの問い（発表のラストに）

> Ractor は Ruby に真の並列性をもたらした。
> しかし Swift との比較で見えてくるのは、
> 「並列性」と「並行性の使いやすさ」は別の問題だということ。
>
> Ruby が次に必要としているのは、
> Ractor・Thread・Fiber を**統合する上位レイヤー**ではないだろうか。
