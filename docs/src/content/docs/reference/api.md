---
title: API リファレンス
description: Tehai（tehai 0.1.0）が公開するすべての型・関数・メソッドの完全な仕様。
---

`import tehai` で利用できるすべての公開シンボルをモジュール別にまとめています。`src/lib.shiki` から再エクスポートされているため、いずれも `tehai.<名前>` として参照できます。

---

## SQL・スキーマ（`sql`）

### `sqlite_schema`

```shiki
pub fn sqlite_schema() -> String
```

SQLite 用の `tehai_jobs` テーブル定義と 3 つのインデックス定義（`tehai_jobs_due`、`tehai_jobs_state`、`tehai_jobs_key`）の DDL 文字列を返します。主キーは `INTEGER PRIMARY KEY AUTOINCREMENT` です。

### `postgres_schema`

```shiki
pub fn postgres_schema() -> String
```

PostgreSQL 用の `tehai_jobs` テーブル定義と 3 つのインデックス定義の DDL 文字列を返します。主キーは `BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY` です。

### `sqlite_statements`

```shiki
pub fn sqlite_statements() -> Array[(String, String)]
```

SQLite 用の名前付き SQL ステートメント 10 件（`tehai_push`〜`tehai_counts`）を `(名前, SQL)` の配列として返します。プレースホルダは `?1`, `?2`, ... です。ホストポリシーの `statements` に追加します。

### `postgres_statements`

```shiki
pub fn postgres_statements() -> Array[(String, String)]
```

PostgreSQL 用の名前付き SQL ステートメント 10 件を `(名前, SQL)` の配列として返します。プレースホルダは `$1`, `$2`, ... で、`tehai_take` に `FOR UPDATE SKIP LOCKED` を含みます。

---

## キューとジョブ（`queue`）

### `Queue`

```shiki
pub struct Queue { /* フィールドは非公開 */ }
```

ホストポリシーで許可されたデータベース上の名前付きキューを表します。`tehai.queue` で作成します。

### `queue`

```shiki
pub fn queue(database: String, name: String) -> Result[Queue, String]
```

データベース名 `database` とキュー名 `name` から `Queue` を生成します。どちらかが空白のみまたは空文字の場合は `Err` を返します。

### `NewJob`

```shiki
pub struct NewJob { /* フィールドは非公開 */ }
```

キューに登録する前のジョブ定義ビルダーです。`tehai.job` で作成し、以下のメソッドで設定します。

#### `NewJob` のメソッド

- `pub fn after(self: Self, delay_ms: Int) -> Self`
  登録時刻から `delay_ms` ミリ秒後に実行するよう設定します。
- `pub fn at(self: Self, time_ms: Int) -> Self`
  指定した Unix ミリ秒以降に実行するよう設定します。
- `pub fn unique(self: Self, key: String) -> Self`
  重複防止キーを設定します。同じキューに同じキーの未完了（`ready` または `running`）ジョブが存在する間、登録をスキップして `None` を返します。空文字は `push` / `push_in` 時にエラーになります。
- `pub fn attempts(self: Self, max: Int) -> Self`
  最大試行回数を設定します。`1`〜`1000` の範囲外は `push` / `push_in` 時にエラーになります。

### `job`

```shiki
pub fn job(payload: String) -> NewJob
```

即時実行（`after(0)`）、重複防止キーなし、最大試行回数 `5` の `NewJob` を生成します。

### `Job`

```shiki
pub struct Job {
  pub id: Int,
  pub queue: String,
  pub payload: String,
  pub attempt: Int,
  pub max_attempts: Int,
  pub claim: Int,
}
```

ワーカーがリースを確保して保持しているジョブを表します。

| フィールド | 型 | 説明 |
| --- | --- | --- |
| `id` | `Int` | ジョブの一意な ID |
| `queue` | `String` | 所属するキュー名 |
| `payload` | `String` | 登録時に渡されたペイロード文字列 |
| `attempt` | `Int` | 現在の試行回数（1 から開始） |
| `max_attempts` | `Int` | 最大試行回数 |
| `claim` | `Int` | 取得のたびに増加する所有権トークン |

### `FailedJob`

```shiki
pub struct FailedJob {
  pub id: Int,
  pub payload: String,
  pub attempt: Int,
  pub last_error: Option[String],
  pub failed_at: Int,
}
```

`Queue.failed` が返す失敗済みジョブの情報です。

| フィールド | 型 | 説明 |
| --- | --- | --- |
| `id` | `Int` | ジョブ ID |
| `payload` | `String` | ペイロード文字列 |
| `attempt` | `Int` | 失敗時点の試行回数 |
| `last_error` | `Option[String]` | 最後に記録されたエラー（最大 1,000 文字） |
| `failed_at` | `Int` | 失敗確定時刻（Unix ミリ秒、`updated_at`） |

### `Counts`

```shiki
pub struct Counts {
  pub ready: Int,
  pub running: Int,
  pub done: Int,
  pub failed: Int,
}
```

`Queue.counts` が返す、キュー内の状態別ジョブ件数です。

### `finish_in`

```shiki
pub async fn finish_in(tx: DbTransaction, job: Job) -> Result[Unit, db.DbError]
  effects { Async, Clock, Database }
```

呼び出し元のトランザクション `tx` 内でジョブの完了（`state = 'done'`）を記録します。リースが切れて別ワーカーに引き継がれていた（`claim` が一致しない）場合は `Err(db.Transaction("another worker took over the job"))` を返すため、呼び出し元がロールバックすることで業務結果と完了状態の二重保存を防げます。

### `Queue` のメソッド

#### `Queue.push`

```shiki
pub async fn push(self: Self, item: NewJob) -> Result[Option[Int], db.DbError]
  effects { Async, Clock, Database }
```

ジョブをキューへ登録します。登録された場合は `Ok(Some(id))`、同じキューに同じ重複防止キーの未完了ジョブが存在してスキップされた場合は `Ok(None)` を返します。設定値が不正な場合は `Err(db.Query(...))` を返します。

#### `Queue.push_in`

```shiki
pub async fn push_in(self: Self, tx: DbTransaction, item: NewJob) -> Result[Option[Int], db.DbError]
  effects { Async, Clock, Database }
```

既存のトランザクション `tx` 内でジョブを登録します。`tx` がコミットされたときにのみワーカーから可視になり、ロールバックすれば取り消されます。戻り値と検証ルールは `push` と同じです。

#### `Queue.take`

```shiki
pub async fn take(self: Self, lease_ms: Int) -> Result[Option[Job], db.DbError]
  effects { Async, Clock, Database }
```

実行可能（`due_at <= now`）なジョブのうち `due_at, id` が最古の 1 件を `lease_ms` ミリ秒のリース付きで取得します。`lease_ms < 1` やリース計算のオーバーフローは `Err(db.Query(...))` を返します。

なお、前回のワーカーが最終試行中に停止してリース期限切れになったジョブ（取得後の `attempt > max_attempts`）を拾った場合は、`"the worker stopped before finishing"` を記録して自動で `failed` へ移し、次のジョブの取得を続けます。

#### `Queue.finish`

```shiki
pub async fn finish(self: Self, job: Job) -> Result[Bool, db.DbError]
  effects { Async, Clock, Database }
```

ジョブを `done` に更新し、`last_error` をクリアします。別のワーカーに引き継がれていた場合は `Ok(false)` を返します。同じ `claim` で `finish_in` 済みのジョブに対して再度呼んでも `Ok(true)` を返し無害です。

#### `Queue.again`

```shiki
pub async fn again(self: Self, job: Job, reason: String, delay_ms: Int) -> Result[Bool, db.DbError]
  effects { Async, Clock, Database }
```

エラー理由 `reason`（先頭 1,000 文字）を記録し、現在時刻から `delay_ms` ミリ秒後に再実行できるよう `state = 'ready'` に戻します。リースを失っていた場合は `Ok(false)` を返します。

#### `Queue.bury`

```shiki
pub async fn bury(self: Self, job: Job, reason: String) -> Result[Bool, db.DbError]
  effects { Async, Clock, Database }
```

エラー理由 `reason`（先頭 1,000 文字）を記録し、再試行を行わずジョブを `state = 'failed'` へ移します。リースを失っていた場合は `Ok(false)` を返します。

#### `Queue.failed`

```shiki
pub async fn failed(self: Self, limit: Int, offset: Int) -> Result[Array[FailedJob], db.DbError]
  effects { Async, Database }
```

失敗したジョブ（`state = 'failed'`）を `id` 昇順で最大 `limit` 件、`offset` 件目から取得します。`limit < 1` または `offset < 0` の場合は `Err(db.Query(...))` を返します。

#### `Queue.retry`

```shiki
pub async fn retry(self: Self, id: Int) -> Result[Bool, db.DbError]
  effects { Async, Clock, Database }
```

失敗ジョブ `id` の `attempt` を `0`、`state` を `'ready'`、`due_at` を現在時刻にリセットして再実行対象に戻します。対象が存在し更新された場合は `Ok(true)` を返します。同じ `dedup_key` を持つ未完了ジョブが別に存在する場合は `Err(db.Constraint(...))` を返します。

#### `Queue.discard`

```shiki
pub async fn discard(self: Self, id: Int) -> Result[Bool, db.DbError]
  effects { Async, Database }
```

指定した `id` の失敗ジョブ（`state = 'failed'`）を削除します。削除された場合は `Ok(true)` を返します。

#### `Queue.purge`

```shiki
pub async fn purge(self: Self, age_ms: Int) -> Result[Int, db.DbError]
  effects { Async, Clock, Database }
```

完了から `age_ms` ミリ秒より長く経過したジョブ（`state = 'done'` かつ `updated_at < now - age_ms`）を削除し、削除件数を返します。`age_ms < 0` は `Err(db.Query(...))` を返します。

#### `Queue.counts`

```shiki
pub async fn counts(self: Self) -> Result[Counts, db.DbError]
  effects { Async, Database }
```

キュー内の `ready`・`running`・`done`・`failed` の件数を集計して返します。

---

## ワーカー（`worker`）

### `Worker`

```shiki
pub struct Worker { /* フィールドは非公開 */ }
```

ワーカーの実行設定（対象キュー、1 試行あたりの制限時間、再試行バックオフ設定）を保持します。

#### `Worker.backoff`

```shiki
pub fn backoff(self: Self, base_ms: Int, max_ms: Int) -> Result[Worker, String]
```

再試行時の指数バックオフ設定（基準待機時間 `base_ms` と上限 `max_ms`）を変更した新しい `Worker` を返します。値は `std.retry.backoff_options` で検証され、不正な場合（例：`base_ms > max_ms` や非正値）は `Err` を返します。

### `worker`

```shiki
pub fn worker(queue: Queue, timeout_ms: Int) -> Result[Worker, String]
```

`queue` を処理する `Worker` を作成します。各試行は `timeout_ms` で打ち切られ、リース期限は `timeout_ms + 10000` ミリ秒になります。

- `timeout_ms` の許容範囲：`1`〜`86400000`（1 ミリ秒〜1 日）
- 既定のバックオフ：`base_ms = 1000`（1 秒）、`max_ms = 3600000`（1 時間）

### `Step`

```shiki
pub enum Step {
  Idle,
  Done(Int),
  Retrying(Int, Int),
  Failed(Int),
  Lost(Int),
}
```

`step` の 1 回の実行結果を表します。

| バリアント | 意味 |
| --- | --- |
| `Idle` | 実行可能なジョブがなかった |
| `Done(id)` | ジョブ `id` が正常完了した |
| `Retrying(id, delay_ms)` | ジョブ `id` が失敗または時間切れになり、`delay_ms` ミリ秒後の再試行へ戻された |
| `Failed(id)` | ジョブ `id` が最大試行回数に達し、失敗ジョブへ移された |
| `Lost(id)` | ジョブ `id` のリースが切れ、別のワーカーに所有権が移っていた |

### `delay_after`

```shiki
pub fn delay_after(job: Job, base_ms: Int, max_ms: Int) -> Result[Int, String]
```

`job.attempt` と `job.id` を使って、次回再試行までの待機時間（ミリ秒）を計算します。`base_ms * 2^(attempt - 1)` を `max_ms` で上限切りした値の 50%〜100% の範囲で、`job.id` に応じたジッターがかかります（`attempt > 64` は指数 63 に丸められます）。

### `step`

```shiki
pub async fn step(
  worker: Worker,
  handler: async fn(Job) -> Result[Unit, String] effects { Async | e },
) -> Result[Step, db.DbError] effects { Async, Clock, Database | e }
```

実行可能なジョブを最大 1 件取得し、`worker.timeout_ms` の時間制限のもとで `handler` を実行して結果を保存します。ハンドラが複数回呼ばれる可能性があるため、冪等に実装するか `finish_in` を併用してください。

### `drain`

```shiki
pub async fn drain(
  worker: Worker,
  handler: async fn(Job) -> Result[Unit, String] effects { Async | e },
) -> Result[Int, db.DbError] effects { Async, Clock, Database | e }
```

`step` が `Step.Idle` を返すまで繰り返し実行し、行った試行回数を返します。cron やワンショット実行に適しています。

### `run`

```shiki
pub async fn run(
  worker: Worker,
  idle_ms: Int,
  handler: async fn(Job) -> Result[Unit, String] effects { Async | e },
) -> Result[Unit, db.DbError] effects { Async, Clock, Database | e }
```

常駐ワーカーとして `step` を繰り返し実行します。

- 実行可能なジョブがない場合、または一時的な DB エラー（`db.retryable(err) == true`）が発生した場合は、`idle_ms` ミリ秒スリープして再開します。
- 恒久的な DB エラー（`db.retryable(err) == false`）が発生した場合は `Err(err)` を返して終了します。
- `idle_ms < 1` の場合、またはホストポリシーが `Task.sleep(idle_ms)` を許可しない場合は即座に `Err(db.Query(...))` を返して停止します。
