# リエントランシー/再入可能性 — Ractor vs Swift Actor の最大の設計差異

## 本質

| | Ractor | Swift Actor |
|---|---|---|
| **リエントランシー** | なし | デフォルトで有効 |
| **receive中に他のメッセージを処理** | できない | できる（await中に別のJobが実行） |
| **デッドロック** | 発生しうる | 構造的にほぼ排除 |
| **状態一貫性** | receive〜次のreceive間は保証 | await前後で壊れうる |

これは「安全だが止まるリスク」vs「止まらないが壊れるリスク」というトレードオフ。

---

## 1. Ractor: なぜリエントラントでないか

### ブロッキングの仕組み

`ractor_receive()` (`ractor_sync.c:1130-1147`) の全体フロー:

```
ractor_receive()
├── ractor_try_receive()  → メッセージがあれば即返却
└── ractor_wait_receive() → なければブロック
    ├── ractor_check_received() → 再チェック
    └── ractor_wait()           → 条件変数で完全にスリープ
        ├── rb_nogvl()          → GVLを解放（他のRactorは実行可能）
        └── ractor_cond_wait()  → OSレベルの条件変数でスリープ
```

**ポイント**: `ractor_wait()` でスレッドが完全にスリープする。
この間、同じRactor内のRubyコードは一切実行されない。

### 再帰ロックの明示的禁止

```c
// ractor.c:45-66
static void ASSERT_ractor_unlocking(rb_ractor_t *r) {
    if (r->sync.locked_by == rb_ractor_self(rb_ec_ractor_ptr(ec))) {
        rb_bug("recursive ractor locking");  // ← リエントランシーを明示的に禁止
    }
}
```

### デッドロックの例

```ruby
r1 = Ractor.new do
  msg = Ractor.receive       # r2からのメッセージを待つ
  Ractor.current.send(msg)
end

r2 = Ractor.new(r1) do |r1|
  r1.send("hello")           # r1に送信
  msg = Ractor.receive       # r1からの返答を待つ → デッドロック！
  # r1はr2のdefault_portにsendしようとするが、
  # r2はreceiveでブロック中...
end
```

### デッドロック検出

VMレベルでブロック中のRactor数を追跡:

```c
// vm_core.h
struct {
    unsigned int cnt;           // 全Ractor数
    unsigned int blocking_cnt;  // ブロック中のRactor数
} ractor;
```

`blocking_cnt == cnt` のとき全Ractorがブロック中 → デッドロック状態。
ただしこれは主にスケジューリング用で、明示的なデッドロック例外を投げるものではない。

### Ractor.select — デッドロック回避の手段

```ruby
# 複数のポートから最初に届いたメッセージを受け取る
Ractor.select(port1, port2, port3)
#=> [受信したport, メッセージ]
```

実装 (`ractor_sync.c:1374-1413`):
1. 全ポートを順番にポーリング（`ractor_try_receive`）
2. メッセージがあるポートがあれば即返却
3. なければ `ractor_wait_receive()` でブロック
4. 起床後、再度全ポートをポーリング

**Erlangのselective receiveとの違い**:
- Erlangはメッセージの**内容**でパターンマッチできる
- Ractor.selectは**ポート単位**の選択のみ
- メッセージ内容によるフィルタリングはできない

---

## 2. Swift Actor: なぜリエントラントなのか

### 仕組み

```
actor A のメソッド foo() を実行中
    ↓
  await bar()  ← サスペンションポイント
    ↓
  実行状態を continuation としてヒープに保存
    ↓
  serial executor が次のキュー内 Job を実行  ← ここがリエントランシー
    ↓
  bar() が完了
    ↓
  continuation を executor のキューに再投入
    ↓
  順番が来たら foo() の続きを実行
```

**重要**: executor はスレッドをブロックしない。
`await` でスレッドを解放し、cooperative thread pool に返す。

### リエントランシーが引き起こすバグ

#### パターン1: 二重API呼び出し

```swift
actor AuthService {
    var accessToken: String?
    
    func getValidToken() async -> String {
        if accessToken == nil {
            // ⚠️ 5つの並行タスクがここに到達
            let token = await refreshToken()  // 5回のAPI呼び出しが発生！
            accessToken = token
        }
        return accessToken!
    }
}
```

5つのタスクが同時に `getValidToken()` を呼ぶと:
1. 全タスクが `accessToken == nil` を確認 → true
2. 全タスクが `await refreshToken()` でサスペンド
3. 各タスクのサスペンド中に他のタスクが実行される
4. 結果: refreshToken が5回呼ばれる

#### パターン2: 残高不整合

```swift
actor BankAccount {
    var balance = 1000
    
    func withdraw(_ amount: Int) async -> Bool {
        guard balance >= amount else { return false }
        // ⚠️ ここで別の引き出しが実行される可能性
        await authorizeWithBank()
        balance -= amount  // 残高がマイナスになりうる！
        return true
    }
}
```

800と500の同時引き出し:
1. タスクA: balance(1000) >= 800 ✓ → await
2. タスクB: balance(1000) >= 500 ✓ → await（Aのawait中に実行）
3. タスクA復帰: balance -= 800 → balance = 200
4. タスクB復帰: balance -= 500 → balance = -300 🔥

### 安全なパターン

#### パターン1: Task重複排除（最も堅牢）

```swift
actor ImageCache {
    enum State {
        case loading(Task<UIImage, Error>)
        case loaded(UIImage)
    }
    private var cache: [URL: State] = [:]
    
    func image(for url: URL) async throws -> UIImage {
        switch cache[url] {
        case .loaded(let img):
            return img
        case .loading(let task):
            return try await task.value  // 既存のタスクを再利用
        case nil:
            let task = Task { try await download(url) }
            cache[url] = .loading(task)  // awaitの前に記録
            do {
                let img = try await task.value
                cache[url] = .loaded(img)
                return img
            } catch {
                cache[url] = nil
                throw error
            }
        }
    }
}
```

#### パターン2: await後の状態再検証

```swift
actor Account {
    var balance = 1000
    
    func withdraw(_ amount: Int) async -> Bool {
        guard balance >= amount else { return false }
        await authorize()
        guard balance >= amount else { return false }  // 再チェック！
        balance -= amount
        return true
    }
}
```

#### パターン3: awaitを先に済ませる

```swift
actor Processor {
    var state: State = .idle
    
    func process(data: Data) async -> Result {
        // 非同期処理を先に完了させる
        let result = await transform(data)
        // 状態変更は同期的に（awaitなし）
        state = .completed(result)
        return result
    }
}
```

### SE-0306 の設計議論

3つの選択肢が検討された:

| 選択肢 | 内容 | 採否 |
|---|---|---|
| A. 非リエントラント | await中に他のメッセージを処理しない | **却下** — デッドロックリスク |
| B. タスクチェーン限定 | 同じタスクチェーン内のみリエントラント | **将来検討** — 技術的課題あり |
| C. 完全リエントラント | あらゆるジョブが実行可能 | **採用** — デッドロック排除を優先 |

> "Reentrancy by default all but eliminates the potential for deadlocks
> and helps ensure that actors can make timely progress within a concurrent system"
> — SE-0306

`@reentrant(never)` のような制御は**まだ実装されていない**。
将来的には Orleans の "call-chain reentrancy" に近いモデルが検討されている。

---

## 3. 対比の構造

### Ractor: 「止まるリスク」を選んだ

```
メッセージA処理中
  ↓
  receive（ブロック）← ここで完全停止
  ↓
  メッセージBが来る
  ↓
  処理再開
  
✅ メッセージA処理中の状態は絶対に壊れない
❌ 他のRactorからの応答待ちでデッドロックしうる
```

### Swift Actor: 「壊れるリスク」を選んだ

```
ジョブA実行中
  ↓
  await（サスペンド）← ここでexecutorが別のジョブを実行
  ↓
  ジョブBが実行される（状態が変わりうる）
  ↓
  ジョブA復帰（状態が変わっているかも！）
  
✅ デッドロックしない（常に前進する）
❌ await前後で状態の一貫性が壊れうる
```

### Erlangとの三者比較

| | Erlang | Ractor | Swift Actor |
|---|---|---|---|
| **リエントランシー** | なし | なし | あり |
| **選択的受信** | パターンマッチ | ポート単位 | なし（FIFO） |
| **デッドロック対策** | selective receive | Ractor.select | リエントランシー |
| **状態保証** | receive間で保証 | receive間で保証 | awaitで壊れうる |
| **思想** | "Let it crash" | Erlang寄り | "Never deadlock" |

### なぜこの違いが生まれたか

**Erlang/Ractor**: プロセス（Ractor）は重い単位。各プロセスが独立して動き、
明示的にメッセージを送受信する。ブロックしても他のプロセスは影響を受けない。

**Swift Actor**: actorは軽い単位。cooperative thread poolのスレッドを共有するため、
1つのactorがスレッドをブロックすると**プール全体のスループットが低下**する。
スレッドをブロックしないためにリエントランシーが必要。

```
根本原因:
  Ractor  → プロセス的（各自のスレッド）→ ブロックしても問題ない → 非リエントラント
  Swift   → cooperative（スレッド共有）→ ブロックは全体に影響  → リエントラント必須
```

---

## 4. 発表で使えるポイント

1. **「同じactorモデルでもリエントランシーが正反対」** — 
   これはスレッドモデル（プロセス的 vs cooperative）の違いから必然的に導かれる

2. **トレードオフの図式**:
   ```
   デッドロックの排除 ←→ 状態一貫性の保証
   
   Ractor:      状態一貫性を優先（デッドロックは開発者の責任）
   Swift Actor: デッドロック排除を優先（状態管理は開発者の責任）
   ```

3. **Ractor.selectはErlangのselective receiveの簡易版** —
   パターンマッチではなくポート単位の選択。これはRubyの設計として意図的にシンプルにしている

4. **Swift actorの「Task重複排除」パターンは、Ractorでは不要** —
   Ractorでは同時に1つのメッセージしか処理しないため、この種のバグが構造的に発生しない

5. **「どちらが正しいか」ではなく「何を守るか」の選択** —
   前回の「コンパイル時 vs 実行時」と同様、言語のアーキテクチャに根ざしたトレードオフ
