# Shareable vs Sendable — 「渡して安全なオブジェクト」の定義の違い

## 本質

Ractor の Shareable と Swift の Sendable は同じ問いに答えている:
**「このオブジェクトを別の実行コンテキストに渡しても安全か？」**

| | Shareable (Ruby) | Sendable (Swift) |
|---|---|---|
| **検証タイミング** | 実行時 | コンパイル時 |
| **宣言方法** | 不要（自動判定） | 型への準拠宣言（多くは暗黙的） |
| **判定方法** | オブジェクトグラフを走査 | 型の構造をチェック |
| **失敗時** | `Ractor::IsolationError`（実行時例外） | コンパイルエラー |

---

## 1. 何が Shareable / Sendable か

### Ruby: Shareable の判定ルール

| オブジェクト | Shareable? | 理由 |
|---|---|---|
| Integer, Float, Symbol | Yes | Immutable（特殊定数） |
| true / false / nil | Yes | Immutable（特殊定数） |
| Frozen String | Yes | Immutable |
| Frozen Array/Hash（中身も frozen） | Yes | 深い freeze が必要 |
| Class / Module | Yes | 常に shareable |
| Ractor / Ractor::Port | Yes | 常に shareable |
| Proc / Lambda | **No**（デフォルト） | `Ractor.shareable_proc` で明示的に作成 |
| Mutable String, Array, Hash | **No** | copy か move で転送 |

**判定は「値」を見る。** 同じ `String` クラスでも、freeze されていれば shareable、されていなければ non-shareable。

```ruby
a = "hello"
Ractor.shareable?(a)         #=> false

b = "hello".freeze
Ractor.shareable?(b)         #=> true

# 深い freeze で shareable にする
data = Ractor.make_shareable({ name: "Ruby", versions: [3, 4] })
Ractor.shareable?(data)      #=> true（Hash も中身も全て frozen）
```

### Swift: Sendable の判定ルール

| 型 | Sendable? | 理由 |
|---|---|---|
| Int, Double, Bool, String | Yes | 値型（コピーセマンティクス） |
| struct（全プロパティが Sendable） | Yes（暗黙的） | 値型 |
| enum（全 associated value が Sendable） | Yes（暗黙的） | 値型 |
| final class（全プロパティが let + Sendable） | Yes（明示宣言必要） | Immutable |
| actor | Yes | 隔離で保護 |
| non-final class | **No** | サブクラスが var を追加する可能性 |
| mutable var を持つ class | **No** | 並行アクセスで壊れうる |
| クロージャ | `@Sendable` を明示 | mutable キャプチャを禁止 |

**判定は「型」を見る。** `struct Article` なら、そのインスタンスは常に Sendable。

```swift
struct Article {
    var id: Int        // Int は Sendable
    var title: String  // String は Sendable
}
// → Article は暗黙的に Sendable（宣言不要）

class MutableData {
    var items: [String] = []
}
// → MutableData は Sendable ではない（コンパイルエラーで転送を禁止）
```

---

## 2. 根本的な違い: 「値」で判定 vs 「型」で判定

これが shareable と Sendable の最も重要な違い。

### Ruby: 同じ型でも値によって shareable かどうかが変わる

```ruby
str1 = "hello"          # Mutable String → non-shareable
str2 = "hello".freeze   # Frozen String  → shareable
# 同じ String クラスだが、freeze の有無で判定が変わる

arr1 = [1, 2, 3]        # Mutable Array → non-shareable
arr2 = [1, 2, 3].freeze # Frozen Array → shareable（中身が全て shareable なら）
```

動的型付けでは型だけでは安全性を判定できないため、**実行時にオブジェクトの状態（frozen か、中身は何か）を走査する必要がある**。

### Swift: 型が決まれば Sendable かどうかは確定する

```swift
struct Point { var x: Int; var y: Int }
// Point は常に Sendable。インスタンスの状態に関係ない。

class Counter { var count = 0 }
// Counter は常に non-Sendable。たとえ count が 0 でも。
```

静的型付けでは型の構造からコンパイル時に判定できるため、**実行時コストはゼロ**。

### 比較

| | Shareable (Ruby) | Sendable (Swift) |
|---|---|---|
| **判定の対象** | オブジェクトの値と状態 | 型の構造 |
| **同じ型で判定が変わる？** | **変わる**（freeze の有無等） | 変わらない |
| **実行時コスト** | あり（オブジェクトグラフ走査） | なし（ゼロコスト） |
| **網羅性** | 実行されたパスのみ | 全コードパス |

---

## 3. shareable / Sendable にする方法

### Ruby: make_shareable で深い freeze

```ruby
# 個別に freeze
config = { db: "postgres", pool: 5 }
Ractor.make_shareable(config)
# → config とその中身が全て deep freeze される
# → 以後 shareable として扱える

# Proc を shareable にする
proc = Ractor.shareable_proc { |x| x * 2 }
Ractor.shareable?(proc)  #=> true
```

`make_shareable` は**破壊的**。元のオブジェクトを freeze してしまう。
「shareable にしたいけど mutable のままでいたい」はできない → copy か move で転送する。

### Swift: 型レベルで Sendable に準拠

```swift
// struct / enum は自動的に Sendable（条件を満たせば）
struct Config: Sendable {  // 明示しなくても暗黙的に準拠
    let db: String
    let pool: Int
}

// class は条件が厳しい
final class Config: Sendable {
    let db: String     // let 必須
    let pool: Int      // let 必須
    // var は使えない（コンパイルエラー）
}
```

Sendable 準拠は**型定義時に決まる**。後からインスタンス単位で変えることはできない。

---

## 4. 逃げ道（エスケープハッチ）

どちらの言語にも「ルールを迂回する手段」がある。

### Ruby: send のデフォルト動作が逃げ道

```ruby
obj = Object.new  # non-shareable
r.send(obj)        # → deep copy されて転送（エラーにはならない）
r.send(obj, move: true)  # → move（元は MovedObject に）
```

Ruby は non-shareable なオブジェクトを送ること自体はエラーにしない。
copy か move で安全に転送する。**制限ではなく変換で対処する**思想。

### Swift: @unchecked Sendable

```swift
final class Cache: @unchecked Sendable {
    private var data: [String: Any] = [:]
    private let lock = NSLock()
    // 開発者が「自分でロックを管理するから安全」と宣言
    // → コンパイラはチェックしない
}
```

`@unchecked Sendable` はコンパイラの検証を放棄する。
**安全性の責任が開発者に移る** — Ractor 的な「自己責任の実行時安全性」への退化とも言える。

### 比較

| | Ruby | Swift |
|---|---|---|
| **non-shareable/non-Sendable の転送** | copy/move で転送可能 | コンパイルエラー（転送不可） |
| **ルール迂回** | 不要（copy がデフォルト） | `@unchecked Sendable` |
| **思想** | 制限より変換 | 制限で安全性を保証 |

---

## 5. 転送時の動作比較

オブジェクトを別の Ractor / Actor に渡すとき、何が起きるか。

### Ruby Ractor

```
r.send(obj)
    |
    ├─ shareable? → そのまま参照共有（ref）— コストゼロ
    ├─ move: true? → 所有権移動（元は MovedObject に）
    └─ else → deep copy
```

3つの転送モードがあり、**開発者が制御できる**。
デフォルトは copy。shareable なら自動的に ref（高速パス）。

### Swift Actor

```
await actor.method(value)
    |
    ├─ Sendable型? → 転送OK（値型ならコピー、参照型なら参照共有）
    ├─ sending パラメータ? → 所有権移動（Region-based isolation で検証）
    └─ non-Sendable? → コンパイルエラー
```

**コンパイラが自動判定**。non-Sendable は転送自体ができない。

### 並べて見る

| 転送モード | Ruby (Ractor) | Swift (Actor) |
|---|---|---|
| **参照共有** | shareable → 自動で ref | Sendable な参照型 → 参照共有 |
| **コピー** | non-shareable → 自動で deep copy | 値型（struct）→ 値コピー |
| **移動** | `send(obj, move: true)` | `sending` パラメータ（SE-0430） |
| **転送不可** | なし（copy がフォールバック） | non-Sendable → コンパイルエラー |

---

## 6. 実用上の影響

### Ruby 開発者が気をつけること

```ruby
# 意図せず大きなオブジェクトを copy してしまう
huge_array = (1..1_000_000).to_a
r.send(huge_array)  # → deep copy で遅い！

# 対策: shareable にするか move する
frozen = Ractor.make_shareable(huge_array.freeze)
r.send(frozen)  # → ref（コストゼロ）

r.send(huge_array, move: true)  # → move（コピーなし）
```

- **パフォーマンスの罠**: non-shareable なオブジェクトの送信は暗黙的に deep copy
- **エラーが出ない**: copy は成功するので、パフォーマンス問題に気づきにくい
- **対策**: `Ractor.shareable?` で確認、`make_shareable` か `move: true` を検討

### Swift 開発者が気をつけること

```swift
class ViewController {  // non-Sendable
    var data: [String] = []
}

Task {
    await actor.process(viewController)
    // ❌ コンパイルエラー: non-Sendable type
}
```

- **コンパイルエラーの壁**: non-Sendable を actor に渡せない
- **@unchecked Sendable の誘惑**: 「とりあえず @unchecked つけておく」は危険
- **対策**: struct に変える、immutable にする、actor で包む

### トレードオフ

| | Ruby | Swift |
|---|---|---|
| **楽な点** | 何でも送れる（copy がフォールバック） | 型が合えば考えなくていい |
| **辛い点** | パフォーマンスの暗黙コスト | non-Sendable の型設計の制約 |
| **失敗モード** | 遅いが動く | コンパイルが通らない |

---

## 7. 発表で使えるポイント

### ストーリー

1. **「渡して安全か？」は同じ問い**
   - Shareable も Sendable も、並行環境での安全な転送を保証する仕組み
2. **答え方が違う**
   - Ruby: 「このオブジェクトの中身を見せて」 → 実行時に走査
   - Swift: 「この型の定義を見せて」 → コンパイル時に判定
3. **どちらにもトレードオフがある**
   - Ruby: 柔軟（何でも送れる）だがコストが見えにくい
   - Swift: 厳格（型が合わないと送れない）だがゼロコスト
4. **逃げ道も対称的**
   - Ruby: copy というフォールバック（制限より変換）
   - Swift: `@unchecked Sendable`（検証を放棄）

### 一言で言うと

> **Shareable は「値の安全性」、Sendable は「型の安全性」。**
> 同じ問いに対して、動的型付けと静的型付けが出した異なる答え。
