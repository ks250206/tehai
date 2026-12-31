---
title: 再試行・失敗管理と DB 運用
description: 指数バックオフとジッターの計算、失敗ジョブの調査・再実行・削除、完了ジョブの整理、SQLite / PostgreSQL のスキーマと運用ポイントを解説します。
---

ジョブはネットワークの一時障害や外部サービスのタイムアウトで失敗することがあります。Tehai は指数バックオフによる自動再試行と、上限到達後の失敗ジョブ管理、そして完了ジョブの整理機能を備えています。

## 再試行と指数バックオフ

ハンドラが `Err(reason)` を返すか、`timeout_ms` を超えてタイムアウトすると、ワーカーは次のルールで処理します。

1. `job.attempt < job.max_attempts` のとき：待機時間 `wait` を計算し、`queue.again(job, reason, wait)` で `state = 'ready'` に戻します。`step` は `Step.Retrying(job.id, wait)` を返します。
2. `job.attempt >= job.max_attempts` のとき：それ以上再試行せず、`queue.bury(job, reason)` で `state = 'failed'` に移します。`step` は `Step.Failed(job.id)` を返します。

### 待機時間の計算とジッター

待機時間は `tehai.delay_after(job, base_ms, max_ms)` で計算されます（内部で `std.retry.backoff_options` と `std.retry.delay_ms` を利用）。

- **既定値**：`base_ms = 1000`（1 秒）、`max_ms = 3600000`（1 時間）
- **指数増加**：試行のたびに上限が倍増します（`base_ms * 2^(attempt - 1)`、`max_ms` で頭打ち、シフト上限は 63）。
- **ジョブごとのジッター**：実際の待機時間は計算された上限の **50%〜100%** の範囲にばらつきます。シードには `job.id` が使われるため、同時に大量のジョブが失敗しても再試行タイミングが分散します（thundering herd の緩和）。

待機間隔を変更したい場合は、`Worker.backoff(base_ms, max_ms)` を使います。

```shiki
// 初回 200ms、最大 30 秒のバックオフに変更
let worker = tehai.worker(queue, 10000)?.backoff(200, 30000)?
```

### エラーメッセージの保存上限とセキュリティ

`again` や `bury` で記録されるエラーメッセージは、テーブル肥大化を防ぐため**先頭の 1,000 文字（Unicode 文字単位）**に切り詰められて `last_error` 列へ保存されます。

:::caution[機密情報をエラーに含めない]
ハンドラが返す `Err(...)` の文字列はそのまま DB の `tehai_jobs.last_error` に保存され、`queue.failed()` で参照できます。パスワード、API トークン、個人情報などをエラーメッセージに含めないでください。
:::

## 失敗したジョブの調査・再実行・削除

最大試行回数に達したジョブは削除されず、`state = 'failed'` として残ります（Dead Letter Queue 相当）。原因を調査・修正した後、個別に再実行または破棄できます。

### 失敗ジョブの一覧を取得する（`failed`）

ページネーション付きで失敗ジョブを取得します（`id` 昇順）。`limit` は 1 以上、`offset` は 0 以上を指定します。

```shiki
let failed_jobs = await queue.failed(50, 0)?
for item in failed_jobs {
  let err_text = item.last_error.unwrap_or("(エラーなし)")
  println(
    "id=" + item.id.to_string() +
    " attempt=" + item.attempt.to_string() +
    " failed_at=" + item.failed_at.to_string() +
    " error=" + err_text
  )
}
```

### 失敗ジョブを再実行する（`retry`）

`queue.retry(id)` は、`state = 'failed'` のジョブの `attempt` を `0` にリセットし、`due_at` を現在時刻にして `state = 'ready'` に戻します。対象が見つかって更新された場合は `true`、存在しないかすでに `failed` 以外の場合は `false` を返します。

```shiki
let retried = await queue.retry(failed_id)?
```

:::note[重複防止キーとの衝突]
失敗ジョブに `dedup_key` が付いており、すでに同じキーを持つ別の未完了ジョブ（`ready` / `running`）が存在する場合、`queue.retry(id)` はユニーク制約違反 `Err(db.Constraint(...))` を返します。既存のジョブが完了してから再実行するか、不要な方を破棄してください。
:::

### 失敗ジョブを削除する（`discard`）

再実行が不要な失敗ジョブは `queue.discard(id)` で削除します。

```shiki
let removed = await queue.discard(failed_id)?
```

## 完了ジョブの整理と監視

### 完了ジョブの定期削除（`purge`）

完了したジョブ（`state = 'done'`）は**自動的には削除されません**。テーブルが増え続けないよう、定期バッチ等から `queue.purge(age_ms)` を呼んで古い完了ジョブを削除してください。

```shiki
// 完了から 7 日以上過ぎたジョブを削除する
let seven_days_ms = 7 * 24 * 60 * 60 * 1000
let deleted = await queue.purge(seven_days_ms)?
println("削除件数: " + deleted.to_string())
```

`age_ms` に `0` を指定すると、現在時刻より前に完了したジョブをすべて削除します（`updated_at < now - age_ms`）。

### 状態ごとの件数を取得する（`counts`）

監視メトリクスやヘルスチェックには `queue.counts()` を使います。

```shiki
let c = await queue.counts()?
println(
  "ready=" + c.ready.to_string() +
  " running=" + c.running.to_string() +
  " done=" + c.done.to_string() +
  " failed=" + c.failed.to_string()
)
```

## データベーススキーマと SQLite / PostgreSQL の違い

### テーブル定義（`tehai_jobs`）

`sqlite_schema()` と `postgres_schema()` は、主キー定義のみ異なる同一構造のテーブルと 3 つのインデックスを生成します。

```sql
CREATE TABLE tehai_jobs(
  id INTEGER PRIMARY KEY AUTOINCREMENT, -- PostgreSQL では BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY
  queue TEXT NOT NULL,
  payload TEXT NOT NULL,
  dedup_key TEXT,
  state TEXT NOT NULL CHECK (state IN ('ready', 'running', 'done', 'failed')),
  attempt BIGINT NOT NULL,
  max_attempts BIGINT NOT NULL,
  claim BIGINT NOT NULL,
  due_at BIGINT NOT NULL,
  last_error TEXT,
  created_at BIGINT NOT NULL,
  updated_at BIGINT NOT NULL
);

CREATE INDEX tehai_jobs_due
  ON tehai_jobs(queue, due_at, id)
  WHERE state IN ('ready', 'running');

CREATE INDEX tehai_jobs_state
  ON tehai_jobs(queue, state, id);

CREATE UNIQUE INDEX tehai_jobs_key
  ON tehai_jobs(queue, dedup_key)
  WHERE state IN ('ready', 'running');
```

このスキーマの設計には次のような工夫があります。

- **`due_at` の兼用**：`state = 'ready'` では「実行開始時刻」、`state = 'running'` では「リース有効期限」を表します。これにより、1 つの部分インデックス `tehai_jobs_due` だけで「新規の実行可能ジョブ」と「ワーカーが停止して期限切れになったジョブ」の両方を高速に検索できます。
- **`claim` による楽観的ロック**：ジョブが `tehai_take` で取得されるたびに `claim = claim + 1` が加算されます。`finish` / `finish_in` / `again` / `bury` はすべて `WHERE id = @1 AND claim = @2` を条件にしているため、リースを失った古いワーカーが新しいワーカーの状態を上書きすることはありません。

### SQLite と PostgreSQL の違い

| 項目 | SQLite | PostgreSQL |
| --- | --- | --- |
| スキーマ生成 | `tehai.sqlite_schema()` | `tehai.postgres_schema()` |
| 名前付き SQL 生成 | `tehai.sqlite_statements()` | `tehai.postgres_statements()` |
| 主キー型 | `INTEGER PRIMARY KEY AUTOINCREMENT` | `BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY` |
| プレースホルダ | `?1`, `?2`, ... | `$1`, `$2`, ... |
| `tehai_take` のロック | なし（SQLite の書き込み直列化に依存） | `FOR UPDATE SKIP LOCKED` |
| 推奨される構成 | 単一ノードのアプリ、軽量ツール、開発・テスト | 複数ノード・高並行度の本番ワーカー群 |

### 登録される 10 個の名前付き SQL

`sqlite_statements()` / `postgres_statements()` は、次の 10 個の名前付きステートメント（`Array[(String, String)]`）を返します。ホストポリシーの `statements` にそのまま追加してください。

- `tehai_push`：ジョブの挿入（`ON CONFLICT DO NOTHING RETURNING id`）
- `tehai_take`：実行可能またはリース期限切れの最古ジョブを 1 件取得
- `tehai_finish`：ジョブを `done` に更新（`finish_in` と `finish` で共用）
- `tehai_again`：ジョブを `ready` に戻し、次回 `due_at` と `last_error` を更新
- `tehai_bury`：ジョブを `failed` に移し、`last_error` を記録
- `tehai_failed`：失敗ジョブのページネーション一覧取得
- `tehai_retry`：失敗ジョブを `ready` かつ `attempt = 0` にリセット
- `tehai_discard`：失敗ジョブを削除
- `tehai_purge`：指定時刻より前に完了した `done` ジョブを削除
- `tehai_counts`：キュー内の `state` ごとの件数集計

### テストと開発時の注意

PostgreSQL を使った結合テストを実行する場合は、`psql` と `127.0.0.1:5432` で動作する PostgreSQL サーバー（ロール名 `tehai`、空のデータベース `tehai`）を用意し、`TEHAI_PG_PASSWORD` を設定して実行します（TLS 接続は未検証です）。

```sh
scripts/check.sh
scripts/check-jobs.sh sqlite
TEHAI_PG_PASSWORD=... scripts/check-jobs.sh postgres
```
