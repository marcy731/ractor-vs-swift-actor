# Ractor vs Swift Actor — 概要比較

## レイヤー構造の違い

```
【Ruby】                          【Swift】
                                  ┌─────────────┐
                                  │ async/await  │ ← 構文層（Ractorに対応物なし）
                                  ├─────────────┤
┌──────────┐                      │    Task      │ ← 実行単位
│  Ractor  │  ←────対応────→      ├─────────────┤
└──────────┘                      │    Actor     │ ← 状態隔離
                                  └─────────────┘
┌──────────┐
│  Thread  │  ←── 部分的に対応 ── │    Task      │
└──────────┘
┌──────────┐
│  Fiber   │  ←── 部分的に対応 ── │ continuation │
└──────────┘
```

Ruby では Ractor/Thread/Fiber が**独立した概念**。
Swift では actor/Task/async-await が**一体化した階層構造**を形成。

## 設計思想

| | Ractor | Swift Actor |
|---|---|---|
| **影響元** | Erlang/OTP | Go + Rust + Pony |
| **モデル** | アクターモデル（プロセス的隔離） | アクターモデル（論理的隔離） |
| **隔離** | 物理的（独自GVL + メモリ空間） | 論理的（serial executor） |
| **安全性の保証** | 実行時 | コンパイル時 |
| **目的** | GVLを超えた並列性 | データ競合の根絶 |

## メッセージパッシング vs 関数呼び出し

**Ractor**: 明示的な send/receive（Port ベース）

```ruby
port = Ractor::Port.new
r = Ractor.new(port) do |port|
  msg = Ractor.receive  # デフォルトポートから受信
  port << msg * 2       # 明示的にポートへ送信
end
r.send(21)              # デフォルトポートに投入
port.receive            #=> 42
```

**Swift Actor**: 透過的な関数呼び出し

```swift
actor Calculator {
    func double(_ n: Int) -> Int { n * 2 }
}
let calc = Calculator()
let result = await calc.double(21)  // 見た目は普通のメソッド呼び出し
```

## リエントランシー

| | Ractor | Swift Actor |
|---|---|---|
| **リエントランシー** | なし（Erlang同様） | デフォルトで有効 |
| **デッドロック** | 発生しうる（相互send） | 構造的に防止 |
| **状態一貫性** | receive間は保証 | await前後で壊れうる |

## データ転送

| | Ractor | Swift Actor |
|---|---|---|
| **コピー** | deep copy（デフォルト） | 値セマンティクス |
| **移動** | `send(obj, move: true)` で元は MovedObject に | `sending` パラメータ（SE-0430）で所有権移動 |
| **参照共有** | shareable オブジェクト（frozen, Integer, Symbol, Class 等） | Sendable 準拠型 |
| **検証** | 実行時 | コンパイル時 |

## スケジューリング

| | Ractor | Swift Actor |
|---|---|---|
| **スレッドモデル** | 各Ractorに独自GVL（内部Threadは共有） | cooperative thread pool |
| **スレッド数** | Ractor数に比例 | CPUコア数 × QoSバケット |
| **優先度** | なし | 6段階 + エスカレーション |
| **キャンセル** | なし | Task.cancel() で伝播 |
| **構造化** | flat | Structured Concurrency（木構造） |
