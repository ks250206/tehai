---
title: ジョブの投入とキュー設計
description: トランザクション内での安全なジョブ登録、遅延・予約実行、重複防止キー、キュー分割の設計方針を解説します。
---

Tehai のジョブ登録は `Queue` と `NewJob` ビルダーの組み合わせで行います。業務データの更新とジョブ登録を原子的に保ちつつ、実行時刻や重複排除を柔軟に指定できます。

## キューを作成する

`tehai.queue(database, name)` は、ホストポリシーに定義したデータベース名と論理キュー名から `Queue` を作ります。

```shiki
let mail_queue = tehai.queue("app", "mail")?
let billing_queue = tehai.queue("app", "billing")?
```

- `database` と `name` のどちらも、前後空白を除いて空文字であってはなりません（空の場合は `Err` を返します）。
- 複数のキューは同じ `tehai_jobs` テーブルを共有し、`queue` 列で完全に分離されます。

## 業務データと同じトランザクションで登録する（`push_in`）

Web アプリやバッチ処理で最も重要なのが、**業務データの変更とジョブの登録を同じトランザクションに収めること**です。

- 業務データの保存後に別トランザクションでジョブを登録すると、途中で障害が起きたときにジョブが欠落します。
- 逆にジョブを先に登録して業務データがロールバックされると、存在しないデータを処理する幽霊ジョブが生まれます。

`queue.push_in(tx, item)` を使えば、コミットされたときにだけジョブがワーカーから見えるようになり、ロールバックすればジョブも同時に取り消されます。

```shiki
import std.db
import tehai

struct Order { number: Int }

async fn place_order(queue: tehai.Queue, number: Int) -> Result[Unit, db.DbError] effects { Async, Clock, Database } {
  let tx = db.check(await Db.begin("app"))?
  let _ = db.check(await Db.execute_in(tx, "order_add", number))?
  let payload = Json.encode(Order { number }).map_err(db.classify)?
  let _ = await queue.push_in(tx, tehai.job(payload).unique("order-" + number.to_string()))?
  db.check(await Db.commit(tx))
}
```

他のテーブル更新とまとめる必要がない場合は、`queue.push(item)` で単独登録できます。

```shiki
let id = await queue.push(tehai.job(payload))?
```

どちらの関数も戻り値は `Result[Option[Int], db.DbError]` です。登録に成功すると新しいジョブ ID が `Some(id)` として返り、重複防止キーによりスキップされた場合は `None` が返ります。

## ペイロードと `NewJob` オプション

`tehai.job(payload)` は任意の文字列（JSON 文字列を想定）をペイロードとする `NewJob` を作ります。既定では「即時実行・重複許可・最大 5 回試行」です。メソッドチェーンで挙動を指定できます。

| メソッド | 意味 | 既定値 | 検証ルール（`push` / `push_in` 時） |
| --- | --- | --- | --- |
| `.after(delay_ms)` | 現在時刻から `delay_ms` ミリ秒後に実行 | 即時（`0`） | 算出された実行時刻が `0` 以上かつオーバーフローしないこと |
| `.at(time_ms)` | 指定した Unix ミリ秒以降に実行 | 即時 | `time_ms >= 0` |
| `.unique(key)` | 同一キューに同じキーの未完了ジョブがあれば登録をスキップ | なし（重複許可） | 空文字列 `""` は不可 |
| `.attempts(max)` | 最大試行回数 | `5` | `1` 以上 `1000` 以下 |

不正な値を渡した場合、`push` または `push_in` が `Err(db.Query(...))` を返します。

### 遅延実行と時刻指定（`after` / `at`）

```shiki
// 5 分後にリマインダーを実行する
let reminder = tehai.job(payload).after(5 * 60 * 1000)
let _ = await queue.push(reminder)?

// 特定の Unix ミリ秒以降に実行する
let scheduled = tehai.job(payload).at(target_unix_ms)
let _ = await queue.push(scheduled)?
```

ワーカーは `due_at <= now` となったジョブを `ORDER BY due_at, id` の順で取得します。同じ `due_at` を持つジョブは登録順（`id` の昇順）に処理されます。

:::note
`after` と `at` を同じ `NewJob` に続けて呼んだ場合は、後に呼んだ指定で上書きされます。
:::

## 重複防止キー（`unique`）の仕組みと設計

`.unique(key)` を指定すると、SQL の部分ユニークインデックスによって重複登録をデータベース側で安全に防ぎます。

```sql
CREATE UNIQUE INDEX tehai_jobs_key
  ON tehai_jobs(queue, dedup_key)
  WHERE state IN ('ready', 'running');
```

この設計により、次の性質があります。

1. **未完了の間だけロックされる**：同じキューに同じ `dedup_key` を持つ `ready` または `running` のジョブが存在する間、`push` / `push_in` は `ON CONFLICT DO NOTHING` で挿入せず `Ok(None)` を返します。
2. **完了・失敗するとキーが解放される**：ジョブが `done` または `failed` に遷移すると部分インデックスの対象から外れるため、同じキーで新しいジョブを再登録できます。
3. **別キューとは干渉しない**：ユニーク制約は `(queue, dedup_key)` 単位です。`"mail"` キューと `"audit"` キューで同じキー `"order-42"` を同時に使えます。
4. **失敗ジョブの `retry(id)` に注意**：失敗したジョブのキーを別の新しいアクティブジョブがすでに使用している場合、古い失敗ジョブに対して `queue.retry(id)` を呼ぶとユニーク制約違反（`Err(db.Constraint(...))`）になります。

### キー設計のヒント

- **エンティティ単位の通知**：`"order-confirm-" + order_id.to_string()` のように操作種別と対象 ID を組み合わせると、リクエストの再送や二重クリックによる重複ジョブを防げます。
- **状態遷移のバージョンを含める**：更新のたびに通知したい場合は `"invoice-" + id.to_string() + "-v" + version.to_string()` のように版数を含めます。
- **ペイロードは小さく保つ**：大きなバイナリや長文を直接 `payload` に入れるのではなく、DB のレコード ID やストレージのキーだけを入れ、ワーカー側で最新データを読み込む設計が推奨されます。

## 優先度や定期実行が必要な場合

Tehai はシンプルさと予測可能性を重視しており、単一キュー内のジョブ優先度や cron スケジューラは意図的に内蔵していません。

- **優先度が必要な場合**：`"urgent"` と `"bulk"` のように用途別のキューに分け、高い優先度のキューに多めのワーカーを割り当ててください。`drain` や `step` を組み合わせれば、高優先度キューを優先的に処理するカスタムループも数行で書けます。
- **定期実行が必要な場合**：OS の cron や外部スケジューラから `tehai.drain` を使うバッチコマンドを起動するか、ジョブを登録する定期タスクを用意してください（`std.cron` との連携は今後の版で検討されています）。
