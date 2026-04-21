# Ruby Ractor vs Swift Actor

Ruby の Ractor と Swift の Actor を並べて比較する調査ノート。
同じ「並行処理の安全性」という目的に対して、動的型付け言語と静的型付け言語がどう異なるアプローチを取るかを掘り下げる。

RubyKaigi 2026 Day 0 合宿の調査資料として作成。

## 核心テーゼ

> Ractor の対比は Swift の actor であり、async/await は別レイヤーの話。
> 同じ「データ競合防止」という目的に対して、動的型付け言語(Ruby)は実行時チェック、
> 静的型付け言語(Swift)はコンパイル時チェックという、型システムに根ざした異なるアプローチを取る。

## 目次

| # | トピック | 概要 |
|---|---------|------|
| 01 | [概要比較](./01_overview_comparison.md) | Ractor と Swift Actor の全体像 |
| 02 | [コンパイル時 vs 実行時](./02_compiletime_vs_runtime.md) | データ競合防止アプローチの本質的違い |
| 03 | [Shareable vs Sendable](./03_shareable_vs_sendable.md) | 「渡して安全なオブジェクト」の定義の違い |
| 04 | [リエントランシー](./04_reentrancy.md) | 「止まるリスク」vs「壊れるリスク」 |
| 05 | [メッセージパッシング vs メソッド呼び出し](./05_message_passing_vs_method_call.md) | 「手紙」vs「電話」 |
| 06 | [構造化並行性と Ruby の未来](./06_structured_concurrency_and_future.md) | Ractor の「上」に何が必要か |
| 07 | [実装比較](./07_hands_on_comparison.md) | 並行 URL フェッチャーと銀行口座で見る使い心地の差 |

## サンプルコード

[`examples/`](./examples/) に両言語の実装を置いている。

| ファイル | 内容 |
|---------|------|
| [`concurrent_fetch.rb`](./examples/concurrent_fetch.rb) | Ractor + Port による並行 URL フェッチ |
| [`concurrent_fetch.swift`](./examples/concurrent_fetch.swift) | TaskGroup による並行 URL フェッチ |
| [`bank_account.rb`](./examples/bank_account.rb) | Ractor による銀行口座（リエントランシー安全性の実証） |
| [`bank_account.swift`](./examples/bank_account.swift) | Swift Actor による銀行口座（リエントランシーの罠と対策） |

### 実行方法

```bash
# Ruby（4.0+ が必要、Ractor::Port API を使用）
ruby examples/concurrent_fetch.rb
ruby examples/bank_account.rb

# Swift（6.0+）
swiftc -parse-as-library -o /tmp/concurrent_fetch examples/concurrent_fetch.swift && /tmp/concurrent_fetch
swiftc -parse-as-library -o /tmp/bank_account examples/bank_account.swift && /tmp/bank_account
```

### ベンチマーク結果

```
Environment: Apple M4 Max (16 cores) / macOS (Darwin 25.4.0 arm64)

[concurrent_fetch] 5 URLs, simulated 0.5-1.5s delay
  Ruby 4.1.0dev:  sequential 4.450s → ractor     1.473s (3.0x)
  Swift 6.2.4:    sequential 3.808s → concurrent  1.413s (2.7x)

[bank_account] 残高1000から800を2タスクが同時に引き出し
  Ruby Ractor:    Worker 0: ok (200) / Worker 1: insufficient (200)  -- 正しく拒否
  Swift Actor:    Worker 0: ok (200) / Worker 1: ok (-600)           -- 残高マイナス！
```

## 比較の全体像

```
         明示的                              透過的
         <-------------------------------------->

Ractor                                Swift Actor
  |                                       |
  send/receive + Port                     await actor.method()
  メッセージパッシング                       メソッド呼び出し
  実行時チェック                             コンパイル時チェック
  Shareable (値で判定)                     Sendable (型で判定)
  リエントランシーなし                        リエントランシーあり
  デッドロックリスク                          論理バグリスク
```

## 参考

- [Ractor design doc (ruby/ruby)](https://github.com/ruby/ruby/blob/master/doc/ractor.md)
- [Feature #21262 - Ractor::Port](https://bugs.ruby-lang.org/issues/21262)
- [笹田耕一「Ractor::Port ― Ractor API 刷新」](https://product.st.inc/entry/2025/06/24/110606)
- [SE-0306: Actors](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0306-actors.md)
- [SE-0302: Sendable](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0302-concurrent-value-and-concurrent-closures.md)
- [SE-0414: Region-Based Isolation](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0414-region-based-isolation.md)
