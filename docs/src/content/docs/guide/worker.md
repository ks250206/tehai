---
title: ワーカーの実行と引き継ぎ
description: run / drain / step の使い分け、時間制限とリース期限、停止ワーカーからの引き継ぎ、finish_in による二重実行対策、並行実行パターンを解説します。
---

Tehai のワーカーは、実行時刻に達したジョブを 1 件ずつ取得してハンドラを呼び出し、結果に応じて完了・再試行・失敗を記録します。ワーカーが途中で異常終了しても、リース期限が過ぎれば別のワーカーが自動的に引き継ぎます。

## ワーカーを作成する

`tehai.worker(queue, timeout_ms)` で `Worker` を作成します。

```shiki
let queue = tehai.queue("app", "mail")?
let worker = tehai.worker(queue, 30000)?
```

- `timeout_ms` は 1 回の試行を打ち切る制限時間（ミリ秒）です。`1` ミリ秒〜 `86400000` ミリ秒（1 日）の範囲で指定します。
- 既定の再試行バックオフは初回 1 秒（`1000` ms）、最大 1 時間（`3600000` ms）です。変更する場合は `.backoff(base_ms, max_ms)?` を続けます。

## 3 つの実行関数：`run`・`drain`・`step`

ワーカーを実行する関数は `Worker` のメソッドではなく、モジュール直下のトップレベル関数として提供されています（Shiki 0.14.1 のネイティブビルドでオープンエフェクトを持つメソッドを扱う制限を避けるためです）。用途に応じて次の 3 つを使い分けます。

| 関数 | 挙動 | 主な用途 |
| --- | --- | --- |
| `tehai.run(worker, idle_ms, handler)` | 恒久的な DB エラーが起きるまでループし続ける。ジョブがないときは `idle_ms` 待機 | 常駐ワーカープロセス |
| `tehai.drain(worker, handler)` | 実行可能なジョブがなくなるまで処理し、試行回数を返して終了 | cron・バッチ起動・テスト |
| `tehai.step(worker, handler)` | 最大 1 件だけ取得して処理し、`Step` 列挙型で結果を返す | カスタムループ・単体検証 |

### 常駐ワーカー（`run`）

```shiki
import std.db
import tehai

let worker = tehai.worker(queue, 30000)?
let handler = async fn(job: tehai.Job) -> Result[Unit, String] effects { Async, Clock, Database } {
  (await process_job(job)).map_err(db.describe)
}

(await tehai.run(worker, 1000, handler)).map_err(db.describe)?
```

`run` の動作には重要なポイントがあります。

- **一時的な DB エラーでは停止しない**：接続断やロック競合など `db.retryable(err)` が `true` のエラーが起きた場合、`run` は終了せず `idle_ms` 待機した後に再開します。
- **恒久的な DB エラーでは終了する**：権限不足、SQL 定義の不足、構文エラーなど待っても回復しないエラーでは `Err(err)` を返して終了します。
- **`idle_ms` の上限に注意**：`idle_ms` は `1` 以上が必要です。既定のホストポリシーでは `Task.sleep` の上限が 10 秒です。10 秒より長い待機間隔を使う場合はホストポリシーの `timeout_ms` も引き上げてください。ポリシーで拒否される長さを渡した場合、`run` は空回りせず即座に `Err(db.Query(...))` を返して停止します。

### 一括処理（`drain`）と 1 件処理（`step`）

cron から定期起動して溜まったジョブを処理し終えたら終了したい場合は `drain` を使います。

```shiki
let count = (await tehai.drain(worker, handler)).map_err(db.describe)?
println("処理した試行回数: " + count.to_string())
```

1 件ごとの遷移を細かく監視・制御したい場合は `step` を使い、`tehai.Step` で分岐します。

```shiki
match await tehai.step(worker, handler)? {
  tehai.Step.Idle => println("実行可能なジョブはありません"),
  tehai.Step.Done(id) => println("完了: " + id.to_string()),
  tehai.Step.Retrying(id, wait_ms) => println("再試行待ち: " + id.to_string() + " (" + wait_ms.to_string() + "ms)"),
  tehai.Step.Failed(id) => println("失敗確定: " + id.to_string()),
  tehai.Step.Lost(id) => println("別ワーカーに引き継がれました: " + id.to_string()),
}
```

## 時間制限・リース・引き継ぎの仕組み

Tehai は **at-least-once（少なくとも 1 回実行）** のモデルを採用しています。

### リース期限と猶予時間（`GRACE_MS`）

`step` がジョブを取得するとき、内部で `queue.take(worker.timeout_ms + 10000)` を呼び出します。

- **ハンドラの制限時間**：`Task.timeout(worker.timeout_ms, handler(job))` により、`timeout_ms` を超えるとハンドラがタイムアウトエラー（`"timeout"`）で打ち切られます。
- **リースの有効期限**：`timeout_ms` に **10 秒（`10000` ms）の猶予時間** を足した時刻が `due_at` に書き込まれます。この猶予は、ハンドラがタイムアウトした後に結果を DB へ書き戻すための時間です。
- **引き継ぎ（Takeover）**：プロセスがクラッシュしたり、ネットワーク分断や極端な遅延で期限内に結果を書き戻せなかったりすると、`state = 'running'` のまま `due_at <= now` となります。すると別のワーカーの `take` がそのジョブを取得し、`attempt` と `claim` をそれぞれ `+1` して処理を引き継ぎます。

:::caution[リース延長 API と長時間ジョブの設計]
Tehai 0.1.0 には実行中のリースを自動延長するハートビート機能はありません。リース時間は `worker(queue, timeout_ms)` で指定した `timeout_ms + 10秒`（最大 1 日 + 10 秒）で決まります。処理時間の目安に合わせて十分な `timeout_ms` を設定するか、大きな処理はより小さなジョブに分割して投入してください。
:::

### 毒ジョブ（ワーカーを毎回落とすジョブ）の保護

もしあるジョブを実行するたびにワーカープロセスが強制終了（OOM やクラッシュなど）してしまう場合でも、無限ループには陥りません。引き継ぎのたびに `attempt` が増加し、`attempt > max_attempts` になった時点で次の `take` が自動的にそのジョブを `failed` へ移し（`last_error = "the worker stopped before finishing"`）、別のジョブの取得へ進みます。

## 同じジョブが 2 回実行される前提で書く

引き継ぎが発生する設計上、同じジョブのハンドラが複数回実行される可能性があります（例：最初のワーカーが長い GC や通信遅延でリースを失い、2 つ目のワーカーが先に完了した後で最初のワーカーが処理を終える場合）。

ハンドラは必ず次のどちらかのパターンで実装してください。

### パターン 1：結果を同じ DB に保存する（`tehai.finish_in`）

業務結果の保存とジョブの完了を 1 つのトランザクションにまとめ、`tehai.finish_in(tx, job)` を呼び出します。

```shiki
import std.db
import tehai

struct Order { number: Int }

async fn confirm(worker_name: String, job: tehai.Job) -> Result[Unit, db.DbError] effects { Async, Clock, Database } {
  let order: Order = Json.decode[Order](job.payload).map_err(db.classify)?
  let tx = db.check(await Db.begin("app"))?
  let _ = db.check(await Db.execute_in(tx, "delivery_add", (order.number, worker_name)))?
  await tehai.finish_in(tx, job)?
  db.check(await Db.commit(tx))
}
```

`finish_in` は `WHERE id = @1 AND claim = @2 AND state IN ('running', 'done')` で更新します。すでに別ワーカーが引き継いで `claim` が進んでいた場合、更新件数が `0` になり `Err(db.Transaction("another worker took over the job"))` を返します。ハンドラがエラーを返すことでトランザクションがロールバックされ、**結果の二重保存を防げます**。

なお、ハンドラ内で `finish_in` をコミットした直後に `step` がもう一度 `queue.finish(job)` を呼びますが、`tehai_finish` は同じ `claim` かつ `state = 'done'` にも一致するため無害に成功し、`Step.Done(job.id)` が返ります。

### パターン 2：メール送信や外部 API 呼び出し

外部サービスへの呼び出しは DB トランザクションに含められないため、次の対策をとります。

- **冪等な操作にする**：何度実行しても最終状態が同じになる処理にする。
- **冪等性キーに `job.id` を渡す**：決済 API やメール配信 API の Idempotency-Key ヘッダーに `job.id`（あるいは業務側の一意キー）を渡し、外部側で重複実行を弾く。

## 複数ワーカーでの並行実行

1 つの `tehai.run`（または `drain`）はジョブを 1 件ずつ直列に処理します。スループットを上げたい場合は次の 2 通りの方法があります。

### 複数プロセスで起動する

最も安全で一般的な方法です。同じキューに対して複数のワーカープロセスを起動します。

- **PostgreSQL**：`tehai_take` が `FOR UPDATE SKIP LOCKED` を使うため、複数プロセスが同じジョブを取り合うことなく高速に並列取得できます。
- **SQLite**：書き込みトランザクションの直列化により安全に分担できます（`examples/orders` の 3 プロセス同時実行テストで検証済み）。

### 1 プロセス内で `Task.join` を使う

同じプロセス内で複数の `tehai.run`（または `drain`）を `Task.join` で並行実行して同時実行数を増やすこともできます。

:::caution[複数サーバー運用時の時刻同期]
実行予定時刻（`due_at`）の判定とリース期限切れの判定には、各ワーカーが動くサーバーの時計（`Clock.now_millis()`）が使われます。複数台でワーカーを動かす場合は、NTP 等で全サーバーの時刻を同期させてください。時計が大きくずれていると、処理中のジョブが早すぎるタイミングで引き継がれる原因になります。
:::

## 低レベル操作（`take` / `finish` / `again` / `bury`）

特殊な制御が必要な場合は、`Worker` を使わずに `Queue` のメソッドを直接呼んでジョブのライフサイクルを管理できます。

- `queue.take(lease_ms)`：指定ミリ秒のリースで最古の実行可能ジョブを 1 件取得
- `queue.finish(job)`：ジョブを `done` に遷移（`claim` が変わっていれば `false`）
- `queue.again(job, reason, delay_ms)`：エラー理由を記録し、`delay_ms` 後に `ready` へ戻す
- `queue.bury(job, reason)`：再試行せず直ちに `failed` へ移す
