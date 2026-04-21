# メッセージパッシング vs メソッド呼び出し — コミュニケーションモデルの違い

## 本質

| | Ractor | Swift Actor |
|---|---|---|
| **通信モデル** | 明示的メッセージパッシング | 透過的メソッド呼び出し |
| **API** | `send` / `receive` | `await actor.method()` |
| **見た目** | 通信していることが明白 | 普通の関数呼び出しに見える |
| **データ転送** | copy / move / ref を明示制御 | コンパイラが自動判定（Sendable） |
| **応答** | 別のsend/receiveが必要 | 戻り値で返る |

Ractorは「手紙を送って返事を待つ」モデル。Swift Actorは「電話をかけて応答を得る」モデル。

---

## 1. Ractor のメッセージパッシング

### API全体像

```ruby
# ===== 送信（非ブロッキング）=====
ractor.send(obj)              # デフォルトポートに送信
ractor.send(obj, move: true)  # 移動セマンティクス（デフォルトポート）
port << obj                   # 特定ポートに送信（port.send(obj) も可）
port.send(obj, move: true)    # 特定ポート + 移動セマンティクス

# ===== 受信（ブロッキング）=====
Ractor.receive                # 自Ractorのデフォルトポートから受信
port.receive                  # 特定ポートから受信（作成者Ractorのみ可）

# ===== 複数待ち =====
Ractor.select(port1, port2)   # 最初に届いたポートから受信

# ===== 終了待ち =====
ractor.join                   # Ractor終了を待つ
ractor.value                  # ブロック返り値を取得（最大1回、Thread#value と対称）
```

### 内部の仕組み

```
送信側                           受信側
                                
r.send(obj)                     Ractor.receive
   |                                |
   v                                v
ractor_send0()                  ractor_receive()
   |                                |
   v                                v
ractor_prepare_payload()        ractor_try_receive()
   |                                |
   ├─ shareable? → ref              ├─ キューにメッセージあり → 返却
   ├─ move?      → ractor_move()    └─ なし → ractor_wait_receive()
   └─ else       → ractor_copy()        |
   |                                     v
   v                                条件変数でスリープ
ractor_basket をキューに投入            （GVL解放）
   |                                     |
   v                                     v
ractor_wakeup_all()             起床 → 再度キューをチェック
```

### 2段階キューシステム

```
送信側ractor                    受信側ractor
                                
port.send(obj) ──────────→ recv_queue（全ポート共通の受信キュー）
                                |
                          receive呼び出し時に振り分け
                                |
                          ┌─────┴─────┐
                          v           v
                    port_0キュー   port_1キュー
                    (default)     (custom)
```

`recv_queue` は全送信元からのメッセージを一旦受け取り、
`receive` 時にポートIDに基づいて各ポートのキューに振り分ける（`ractor_deliver_incoming_messages`）。

### Ractor.new の引数もメッセージ

```ruby
r = Ractor.new("hello", 42) do |msg, num|
  # msg = "hello", num = 42
end
```

内部では `rb_ractor_send_parameters()` が各引数を順に `default_port` に `send` し、
新Ractor側で `rb_ractor_receive_parameters()` が同数回 `receive` する（`ractor.c:633-647`）。

つまり**引数渡しもメッセージパッシング**。通常の関数引数のように見えるが、
copy/move のセマンティクスが適用される。

### キューの特性

| 特性 | 値 |
|---|---|
| **バッファ** | 無制限（unbounded） |
| **バックプレッシャー** | なし |
| **送信** | 非ブロッキング（即座に返る） |
| **受信** | ブロッキング（メッセージが届くまで待つ） |
| **順序** | FIFO（ポートごとに保証） |

### リクエスト-レスポンスのパターン

Ractorで「呼び出して結果を受け取る」には2往復のメッセージが必要:

```ruby
# ワーカーRactor
worker = Ractor.new do
  loop do
    port, request = Ractor.receive  # [返信先ポート, リクエスト]
    result = request * 2
    port.send(result)               # 返信先ポートに結果を送信
  end
end

# 呼び出し側
reply_port = Ractor::Port.new
worker.send([reply_port, 21])       # リクエスト送信
answer = reply_port.receive         # 結果受信
#=> 42
```

**3つのステップが必要:**
1. 返信用ポートを作成
2. ポートとリクエストを一緒に送信
3. 返信用ポートで結果を待つ

### monitor — 簡易的なスーパーバイザー

```ruby
port = Ractor::Port.new
r = Ractor.new { heavy_work() }
r.monitor(port)

# rが終了すると port に :exited または :aborted が届く
result = port.receive  #=> :exited or :aborted
```

`join` と `value` も内部的に monitor を使って実装されている（`ractor.rb:585-614`）。
Erlangのスーパーバイザーツリーほど高機能ではないが、終了通知の仕組みは備えている。

---

## 2. Swift Actor のメソッド呼び出し

### 呼び出しの見た目

```swift
actor BankAccount {
    var balance: Double = 0
    
    func deposit(_ amount: Double) -> Double {
        balance += amount
        return balance
    }
}

let account = BankAccount()
let newBalance = await account.deposit(100)  // 普通のメソッド呼び出しに見える
```

### コンパイラが裏でやっていること

```
await account.deposit(100)
        |
        v
コンパイラの変換
        |
        v
1. continuation（再開情報）をヒープに確保
2. Job（実行単位）を作成
3. account の serial executor のキューに enqueue
4. 呼び出し元スレッドを解放（cooperative pool に返す）
        |
        v
executor が Job を実行
        |
        v
5. deposit() が同期的に実行される
6. 戻り値を continuation に書き込む
7. 呼び出し元の continuation を executor に re-enqueue
        |
        v
8. 呼び出し元が復帰、戻り値を受け取る
```

### 呼び出しコンテキストによる振る舞いの違い

```swift
actor A {
    var x = 0
    
    func foo() {
        x += 1              // ✅ 同期呼び出し（self内、executorを経由しない）
    }
    
    func bar() async {
        foo()                // ✅ 同期呼び出し（self内）
        await otherActor.baz()  // ⚠️ 非同期（executor切り替え発生）
    }
}

// 外部から
await a.foo()               // ⚠️ 非同期（executorキューに投入）
```

| 呼び出し元 | 呼び出し先 | await必要？ | executor経由？ |
|---|---|---|---|
| actor自身(self) | 同actor のメソッド | 不要 | 不要（直接呼び出し） |
| actor自身(self) | 他actorのメソッド | 必要 | 必要 |
| 外部（非isolated） | actorのメソッド | 必要 | 必要 |
| nonisolated関数 | actorのメソッド | 必要 | 必要 |

### nonisolated — executor をバイパス

```swift
actor User {
    let id: UUID                      // let → 暗黙的にnonisolated
    nonisolated var displayName: String {
        id.uuidString                 // letプロパティのみアクセス可
    }
}

let name = user.displayName           // awaitなし！executorを経由しない
```

`nonisolated` メソッドは:
- executorのキューに入らない（直接呼び出し）
- actorのmutable状態にアクセスできない
- Sendable な値のみを扱える

### isolated パラメータ（SE-0313）

```swift
// actorのメソッドでなくても、actor隔離のコンテキストで実行できる
func transfer(
    amount: Double,
    from source: isolated BankAccount,  // この関数はsourceのexecutor上で実行
    to destination: BankAccount
) async {
    source.balance -= amount            // ✅ awaitなし（sourceに隔離されている）
    await destination.deposit(amount)   // ⚠️ awaitが必要（別のactor）
}
```

### 実行時コスト

| 操作 | コスト |
|---|---|
| self内の同期呼び出し | ほぼゼロ（通常の関数呼び出し） |
| cross-actor呼び出し | マイクロ秒オーダー（executor enqueue + context switch） |
| nonisolated呼び出し | ほぼゼロ（executorバイパス） |

---

## 3. 本質的な比較

### コミュニケーションのトポロジー

**Ractor: 非同期・片方向・明示的**

```
Ractor A                    Ractor B
   |                           |
   |--- send(request) -------->|  ← 片方向
   |                           |--- 処理
   |                           |
   |<---- send(response) ------|  ← 返答も別の send
   |                           |
```

**Swift Actor: 非同期・双方向・透過的**

```
Task                        Actor
   |                           |
   |--- await method(arg) ---->|  ← 呼び出しと応答が一体
   |         (suspend)         |--- 処理
   |                           |
   |<---- return value --------|  ← 戻り値として返る
   |         (resume)          |
```

### request-response の記述量

**Ractor（明示的な3ステップ）:**
```ruby
reply_port = Ractor::Port.new
worker.send([reply_port, request])
result = reply_port.receive
```

**Swift Actor（1行）:**
```swift
let result = await worker.process(request)
```

### データ転送の制御

**Ractor: 開発者が選択**

```ruby
r.send(obj)              # 自動判定（shareable → ref, else → copy）
r.send(obj, move: true)  # 明示的にmove
Ractor.make_shareable(obj) # 明示的にshareable化
```

3つの転送モード:
- `ref`: shareableオブジェクトの参照共有（コストゼロ）
- `copy`: deep copy（`#clone` の再帰的適用）
- `move`: 所有権移動（元は `Ractor::MovedObject` に変身）

**Swift Actor: コンパイラが自動判定**

```swift
await actor.method(value)   // Sendableならそのまま、非Sendableならコンパイルエラー
```

- 値型（struct）: コピー（値セマンティクス）
- Sendable準拠: コピー許可
- 非Sendable: コンパイルエラー（転送できない）
- `sending` パラメータ（SE-0430）: 所有権移動を明示

### 3つのプログラミングモデルの比較

```
         明示的                              透過的
         ←──────────────────────────────────→
         
Erlang   Ractor        Orleans    Swift Actor
  |        |              |           |
  v        v              v           v
パターン   send/receive   async RPC   await method()
マッチ    + Port          + virtual   + Sendable
                          actor       + isolation
```

| | Erlang | Ractor | Orleans | Swift Actor |
|---|---|---|---|---|
| **メッセージ型** | any (動的) | any (動的) | 型付きインターフェース | 型付きメソッド |
| **パターンマッチ** | あり | なし（ポート単位） | なし | なし |
| **request-response** | 明示的 | 明示的 | 透過的 | 透過的 |
| **分散対応** | 組み込み | なし | 組み込み | Distributed Actor |
| **バックプレッシャー** | メールボックス制限可 | なし | なし | なし |
| **型安全性** | なし | 実行時 | インターフェース | コンパイル時 |

---

## 4. 設計トレードオフ

### 明示的メッセージパッシングの利点

1. **通信の可視性**: `send`/`receive` が明示されているため、データフローが追いやすい
2. **非同期性の明確さ**: 送信と受信が分離しているので、非同期であることが自明
3. **転送モードの制御**: copy/move/ref を開発者が選べる
4. **fire-and-forget**: 応答を待たない片方向通信が自然に書ける
5. **パイプラインパターン**: 複数のRactorをパイプラインで繋ぐのが直感的

```ruby
# パイプライン: reader → parser → writer
reader = Ractor.new(parser) { |next_r| ... next_r.send(data) }
parser = Ractor.new(writer) { |next_r| ... next_r.send(parsed) }
writer = Ractor.new { ... }
```

### 透過的メソッド呼び出しの利点

1. **学習コスト**: 既存のメソッド呼び出しの延長で並行処理が書ける
2. **リファクタリング容易性**: classをactorに変えるだけで並行安全に
3. **型安全性**: 引数・戻り値の型がコンパイル時にチェックされる
4. **request-responseの簡潔さ**: 1行で呼び出しと結果取得
5. **IDE支援**: 補完、型推論、エラー表示が通常のメソッドと同じ

```swift
// classからactorへの移行は最小限の変更
class BankAccount { ... }   // 変更前
actor BankAccount { ... }   // 変更後（呼び出し側にawaitを追加するだけ）
```

### 明示的メッセージパッシングの欠点

1. **ボイラープレート**: request-responseに3ステップ必要
2. **型安全性の欠如**: メッセージの型が実行時まで不明
3. **プロトコルの手動実装**: メッセージの種類分けを開発者が設計する必要がある

```ruby
# よくあるパターン: メッセージの種類を手動で分岐
loop do
  msg = Ractor.receive
  case msg
  in [:deposit, amount, reply_port]
    reply_port.send(do_deposit(amount))
  in [:withdraw, amount, reply_port]
    reply_port.send(do_withdraw(amount))
  in [:balance, reply_port]
    reply_port.send(@balance)
  end
end
```

### 透過的メソッド呼び出しの欠点

1. **非同期性の隠蔽**: `await` は付くが、executorキューイングの存在が見えにくい
2. **パフォーマンスの非直感性**: cross-actor呼び出しのコストが見た目から推測しづらい
3. **fire-and-forgetが不自然**: 応答を待たない通信には `Task { await ... }` が必要
4. **リエントランシー問題**: 透過的だからこそ、状態変化に気づきにくい

---

## 5. 発表で使えるポイント

1. **「手紙 vs 電話」の比喩**:
   - Ractor = 手紙（送る・届く・読む・返事を書く・送る — 各ステップが明示的）
   - Swift Actor = 電話（かける・話す・応答を得る — 一連の流れが統合）
   - どちらが良いかではなく、通信の性質が異なる

2. **Ractor.new の引数がメッセージパッシング** —
   一見普通のブロック引数に見えるが、内部では `send`/`receive` で転送されている。
   これはRactorの「全てがメッセージ」という哲学の表れ

3. **Swift Actorの「見た目の罠」** —
   `await actor.method()` は普通のメソッド呼び出しに見えるが、
   裏ではcontinuation確保 → executor enqueue → context switch が起きている。
   透過性はメリットだが、コストの隠蔽でもある

4. **request-responseの記述量の差は設計思想の差** —
   Ractorの3ステップは冗長に見えるが、非同期通信の各段階が可視化されている。
   Swift の1行は便利だが、裏の複雑さを隠している。
   **明示性 vs 利便性** のトレードオフ

5. **PortはChannelではなくアクターモデルの延長**
   ([笹田氏の解説](https://product.st.inc/entry/2025/06/24/110606)) —
   5年間Channel案を検討した末にPortを選んだ理由は「アクターモデルらしさ」。
   Portの実体は「送信先Ractor + 一意タグ」であり、メッセージは常にRactorに届く。
   Goのchannelは「共有の通信路」だが、Portは「Ractorへの名前付き受信口」。
   受信箱の奪い合い問題を解決しつつ、コピーも1回で済む軽量設計
