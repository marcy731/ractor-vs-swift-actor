# コンパイル時 vs 実行時 — データ競合防止の2つのアプローチ

## 本質

同じ問題（並行環境でのデータ競合防止）に対して：

- **Ruby (Ractor)**: 実行時にオブジェクトグラフを走査して安全性を検証
- **Swift (Actor)**: コンパイル時に型システムで安全性を証明

この違いは言語の型システムに根ざしている。動的型付けのRubyには「コンパイル時にすべてのデータフローを検証する」という選択肢がそもそもない。

---

## 1. Ruby Ractor の実行時チェック

### チェックポイント一覧

Ractorは以下のタイミングで実行時チェックを行う：

| チェックポイント | 場所 | 内容 |
|---|---|---|
| メッセージ送信 | `ractor_sync.c` | shareable判定 → copy/move/ref を決定 |
| グローバル変数アクセス | `variable.c:602` | 非mainRactorからのアクセスを禁止 |
| 定数アクセス | `vm_insnhelper.c:1145` | 非shareableな定数の読み取りを禁止 |
| 定数代入 | `variable.c:3896` | 非shareableな値の代入を禁止 |
| クラス変数 | `variable.c:1215` | 非mainRactorからの読み書きを禁止 |
| クラス/モジュールのivar | `variable.c:1206` | 非mainRactorからの変更を禁止 |
| Proc生成 | `vm.c:1464` | 非shareableな外部変数のキャプチャを禁止 |
| fork | `process.c:4125` | 非mainRactorからのforkを禁止 |
| (debug) スタック操作 | `vm_insnhelper.h:113` | 全てのPUSHで所属Ractorを確認 |

### shareable判定の2段階

```
rb_ractor_shareable_p(obj)          # include/ruby/ractor.h:249
├── RB_SPECIAL_CONST_P(obj)?  → true   # Integer, Symbol, true/false/nil
├── RB_OBJ_SHAREABLE_P(obj)? → true   # RUBY_FL_SHAREABLE フラグ（高速パス）
└── rb_ractor_shareable_p_continue()   # オブジェクトグラフの完全走査
    └── obj_traverse_i()               # ractor.c:1292
        ├── 既にshareable → skip
        ├── Class/Module → skip (常にshareable)
        ├── frozen && allowed → 子要素を再帰チェック
        └── それ以外 → FAIL (unshareable)
```

### オブジェクトグラフ走査の詳細

`obj_traverse_i()` (`ractor.c:1292-1406`) は以下を再帰的にたどる：

```
対象オブジェクト
├── インスタンス変数（全型共通）
├── Array → 全要素
├── Hash → 全キー・値・デフォルト値
├── Struct → 全フィールド
├── Rational → 分子・分母
├── Complex → 実部・虚部
├── Match → 対象文字列
└── T_DATA/T_IMEMO → rb_objspace_reachable_objects_from()
```

循環参照は `st_table` で訪問済みオブジェクトを追跡して回避。

### コピーと移動の実装

**コピー** (`ractor.c:2094-2123`):
```
各非shareableオブジェクトに対して #clone を呼ぶ
shareableオブジェクトはそのまま参照共有
```

**移動** (`ractor.c:2007-2067`):
```
1. 新しいヒープスロットを確保（NEWOBJ_OF）
2. メモリ内容をmemcpy
3. 元オブジェクトをゼロクリア
4. 元のクラスを rb_cRactorMovedObject に差し替え
5. 元をfreeze → 以後アクセスするとエラー
```

移動セマンティクスはRustのmoveに似ているが、**実行時に強制**される点が決定的に異なる。
Rustではコンパイラが所有権を追跡するため、移動後のアクセスはコンパイルエラーになる。

### IsolationError の発生パターン

```ruby
# グローバル変数
Ractor.new { $global }
# => Ractor::IsolationError: can not access global variable $global from non-main Ractor

# 非shareableな定数
MUTABLE = [1, 2, 3]
Ractor.new { MUTABLE }
# => Ractor::IsolationError: can not access non-shareable objects in constant

# クラス変数
class Foo; @@bar = 1; end
Ractor.new { Foo.class_variable_get(:@@bar) }
# => Ractor::IsolationError: can not read non-shareable class variable

# 非shareableオブジェクトの送信
obj = Object.new
Ractor.new { |o| o }.send(obj)
# → deep copy される（エラーではなくコピー）

# Procの外部変数キャプチャ
x = [1, 2, 3]  # mutable
Ractor.new { Ractor.make_shareable(Proc.new { x }) }
# => Ractor::IsolationError: cannot make a shareable Proc
```

### 所属チェック（debug mode）

`RACTOR_CHECK_MODE > 0` のとき、各オブジェクトのヒープスロット末尾に
32bit の ractor_id を記録（`ractor_core.h:287`）:

```c
#define RACTOR_BELONGING_ID(obj) \
    (*(uint32_t *)(((uintptr_t)(obj)) + rb_gc_obj_slot_size(obj)))
```

VMのスタック操作（`SET_SV` マクロ）のたびに所属をチェック：
```c
// vm_insnhelper.h:113
#define SET_SV(x)  (*GET_SP() = rb_ractor_confirm_belonging(x))
```

違反時は `rb_bug()` で即座にクラッシュ。これはユーザー向けではなく、
Ruby本体の開発者がRactor実装のバグを検出するためのメカニズム。

---

## 2. Swift Actor のコンパイル時チェック

### Sendable — 型レベルの安全性宣言

`Sendable` はマーカープロトコル（メソッドなし）。
「この型のインスタンスはactor間で安全に受け渡せる」というコンパイル時の契約。

#### 型ごとのルール

**構造体 (struct)**:
```swift
// 暗黙的にSendable（全stored propertyがSendableなら）
struct Article {
    var id: Int       // Int: Sendable
    var title: String // String: Sendable
}
// → Article は自動的にSendable
```

**列挙型 (enum)**:
```swift
// 暗黙的にSendable（全associated valueがSendableなら）
enum Result {
    case success(Int)
    case failure(String)
}
```

**クラス (class)**:
```swift
// ❌ コンパイルエラー: Non-final class cannot conform to Sendable
class User: Sendable {
    let name: String
}

// ✅ OK: final + 全プロパティが let + Sendable型
final class User: Sendable {
    let name: String
    let id: Int
}

// ✅ @unchecked: 開発者が安全性を保証（コンパイラはチェックしない）
final class Cache: @unchecked Sendable {
    private var data: [String: Any] = [:]
    private let lock = NSLock()
}
```

**クロージャ**:
```swift
// @Sendable クロージャは mutable変数をキャプチャできない
var count = 0
let closure: @Sendable () -> Void = {
    print(count)  // ❌ Error: Reference to captured var in @Sendable closure
}

// letならOK
let count = 42
let closure: @Sendable () -> Void = {
    print(count)  // ✅ OK: immutable capture
}
```

### Actor隔離のコンパイル時強制

```swift
actor BankAccount {
    var balance: Double = 0  // actor-isolated（デフォルト）
    
    func withdraw(_ amount: Double) -> Double {
        balance -= amount  // ✅ self内からの同期アクセス
        return balance
    }
}

// 外部から
let account = BankAccount()
let b = account.balance         // ❌ Error: actor-isolated property
let b = await account.balance   // ✅ awaitで非同期アクセス
account.balance = 100           // ❌ Error: cannot mutate from outside
```

### nonisolated — 隔離からの離脱

```swift
actor BankAccount {
    let holder: String          // letは暗黙的にnonisolated
    
    nonisolated var display: String {
        holder                  // ✅ letプロパティへのアクセスのみ
        // balance             // ❌ actor-isolated propertyにはアクセス不可
    }
}

let name = account.display      // awaitなしでアクセス可能
```

### 厳格さの段階的進化

| バージョン | レベル | 挙動 |
|---|---|---|
| Swift 5.5 | Minimal | 明示的なSendable宣言のみチェック |
| Swift 5.7+ | Targeted | 並行性機能を使うコードでチェック |
| Swift 6.0 | Complete | **モジュール全体で強制** |

Swift 6.0 の目標: **データ競合を起こすコードはコンパイルが通らない**

### Region-Based Isolation (SE-0414) — 精度の向上

Swift 5.10以前は保守的すぎて安全なコードも拒否していた。
SE-0414では制御フローを追跡して、非Sendable型でも安全な転送を許可：

```swift
class NonSendable { var value = 0 }

func example() async {
    let x = NonSendable()
    await actor.process(x)  // SE-0414以前: ❌ / 以後: ✅
    // xはもうここでは使わないので安全
}
```

---

## 3. 本質的な比較

### 検出タイミングとコスト

| | Ractor (実行時) | Swift Actor (コンパイル時) |
|---|---|---|
| **検出タイミング** | プログラム実行中 | ビルド時 |
| **カバレッジ** | 実行されたパスのみ | 全コードパス |
| **実行コスト** | あり（走査、コピー、ロック） | なし（ゼロコスト抽象化） |
| **偽陰性** | あり（未実行パスは検査されない） | なし（型が通れば安全） |
| **偽陽性** | 少ない | あり（安全なコードの拒否。SE-0414で改善中） |
| **開発体験** | テストで発見 | エディタで即座にフィードバック |

### なぜこの違いが生まれるのか

```
Ruby:
  動的型付け → 変数の型が実行時まで不明
  → コンパイル時に「このオブジェクトはshareable か？」を判定できない
  → 実行時チェックが唯一の選択肢
  → オブジェクトグラフ走査のコストが発生

Swift:
  静的型付け → 全ての型が宣言時に確定
  → Sendableという型レベルの制約でshareable性を表現可能
  → コンパイラが型の流れを追跡して安全性を証明
  → 実行時コストゼロ
```

### トレードオフの図式

```
           安全性の保証
           ↑
   Swift   ●─────── コンパイル時に全パス検証
           │         代償: 厳格な型制約、学習コスト、偽陽性
           │
           │
   Ractor  ●─────── 実行時に通過パスを検証
           │         代償: 実行コスト、未検査パスのリスク
           │
           └──────────────────────→ 柔軟性・表現力
```

### 興味深いポイント

1. **Ractorの `move` は Rust的だが実行時**
   - Rust: コンパイル時に所有権追跡。移動後のアクセスはコンパイルエラー
   - Ractor: `send(obj, move: true)` で移動後のオブジェクトを `Ractor::MovedObject` に変身させる力技
   - Ruby 4.0+ でも `move: true` オプションは健在（Port 経由の送信でも使用可能）
   - 動的型付け言語でmoveセマンティクスを実現するための創造的な解法

2. **Swift の `@unchecked Sendable` は「実行時チェックへの退化」**
   - コンパイラの検証を放棄し、開発者の責任に委ねる
   - Ractor的な「自己責任の実行時安全性」に逆戻り
   - 静的型付けでも逃げ道が必要になるケースがある

3. **`RUBY_FL_SHAREABLE` フラグは「型情報の代替」**
   - 型がないRubyでは、オブジェクトにフラグを立てることで「shareable型」を表現
   - 一度走査して安全と確認したらフラグを立て、以降は高速パスで判定
   - 実行時に型情報を「発見」して「記録」するアプローチ

4. **debug modeの所属チェックは「Sendableの実行時版」**
   - `RACTOR_CHECK_MODE > 0` で全スタック操作に所属チェックが入る
   - Swiftのコンパイラがやっていることを、実行時に（高コストで）再現
   - Ruby本体の開発者向けの安全ネット

---

## 4. 発表で使える対比構造

### ストーリーライン案

```
1. 問題提起: 並行プログラミングでデータ競合をどう防ぐか？
2. Ruby (Ractor): 実行時にオブジェクトグラフを走査する
   - shareable判定の2段階（フラグ → 完全走査）
   - copy/move/refの3つの転送モード
   - IsolationErrorという実行時フィードバック
3. Swift (Actor): コンパイル時に型システムで証明する
   - Sendableプロトコルという型制約
   - actor isolationというコンパイラチェック
   - Complete checking（Swift 6.0）でデータ競合 = コンパイルエラー
4. どちらが優れているか？→ トレードオフ
   - Rubyの柔軟性 vs Swiftの安全性
   - 実行コスト vs 型制約のコスト
   - Ractorの move = 動的型付けでのmoveセマンティクスという独創性
5. 未来: Rubyに型が入ると何が変わるか？
   - RBSの発展がRactorの安全性検証にもたらす可能性
```
