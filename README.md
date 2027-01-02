# tehai（手配）

[Shiki](https://github.com/ks250206/shiki-lang) Edition 2026 向けの永続ジョブキューです。ジョブを SQLite または PostgreSQL に保存し、複数のワーカーで分担します。

- 業務データの更新と同じトランザクションでジョブを登録できます。
- 実行時刻の指定、重複登録の防止、間隔を延ばしながらの再試行に対応します。
- ワーカーが途中で止まったジョブは、期限が過ぎると別のワーカーが引き継ぎます。
- 上限まで失敗したジョブは残り、一覧、再実行、削除ができます。

## 同じジョブが2回動くことがあります

引き継ぎがあるため、1つのジョブの処理が複数回実行される場合があります。処理は次のどちらかの形で書いてください。

- **結果を同じ DB に保存する処理:** `finish_in` で、結果の保存とジョブの完了を1つのトランザクションにまとめます。引き継がれた後の古いワーカーはエラーになり、結果は二重に保存されません。
- **メール送信など外部への処理:** 2回実行されても問題のない内容にするか、送信先の重複防止キーに `job.id` を渡します。

## サンプルを試す

[Shiki CLI 0.15.2](https://github.com/ks250206/shiki-lang/releases/tag/v0.15.2)、Bash、`sqlite3` CLI を使います。

```sh
git clone https://github.com/ks250206/tehai.git
cd tehai
scripts/check-jobs.sh sqlite
```

[注文のサンプル](examples/orders/src/main.shiki)を一時ディレクトリの DB で動かします。120件のジョブのうち1件を、取得した直後に終了するプロセスに渡し、残りと合わせて3つのプロセスで処理します。最後に、全件が1回ずつ保存されたことを確認します。

## 導入

アプリと同じ親ディレクトリにこのリポジトリを置き、アプリ側で実行します。

```sh
shiki add tehai --path ../tehai
```

DB には次の2つを用意します。[サンプルの setup](examples/orders/src/setup.shiki) は、両方をまとめて出力する例です。

| 用意するもの | SQLite | PostgreSQL |
| --- | --- | --- |
| テーブル定義。マイグレーションに加えます | `sqlite_schema()` | `postgres_schema()` |
| 名前付き SQL。ポリシーの `statements` に加えます | `sqlite_statements()` | `postgres_statements()` |

## ジョブを登録する

```shiki
let queue = tehai.queue("app", "mail")?

let tx = db.check(await Db.begin("app"))?
let _ = db.check(await Db.execute_in(tx, "order_add", number))?
let _ = await queue.push_in(tx, tehai.job(payload).unique("order-1"))?
db.check(await Db.commit(tx))?
```

`"app"` はポリシーに書いた DB の名前、`"mail"` はキューの名前です。`payload` は任意の文字列で、JSON を入れる使い方を想定しています。トランザクションが不要なら `queue.push(job)` を使います。

| 指定 | 意味 | 既定値 |
| --- | --- | --- |
| `.after(ms)` | 指定した時間が過ぎてから実行 | すぐ実行 |
| `.at(unix_ms)` | 指定した時刻以降に実行 | すぐ実行 |
| `.unique(key)` | 同じキューに同じキーの未完了ジョブがあれば登録せず、`None` を返す | 重複を許可 |
| `.attempts(n)` | 最大の試行回数（1〜1000） | 5 |

## ジョブを処理する

```shiki
let worker = tehai.worker(queue, 30000)?
let handler = async fn(job: tehai.Job) -> Result[Unit, String] effects { Async, Clock, Database } {
  (await confirm(job)).map_err(db.describe)
}
(await tehai.run(worker, 1000, handler)).map_err(db.describe)?
```

- `run` は動き続けます。待っているジョブをすべて処理して終えるなら `tehai.drain(worker, handler)`、1件だけなら `tehai.step(worker, handler)` を使います。
- `worker(queue, timeout_ms)` は、1回の処理を `timeout_ms` で打ち切ります。ワーカーがジョブを確保する期限は、それより10秒長くなります。
- `tehai.run(worker, idle_ms, handler)` は処理を続け、ジョブがなければ `idle_ms` ごとに確認します。既定のポリシーで指定できるのは10秒までです。延ばす場合はポリシーの `timeout_ms` も上げてください。
- `run` は接続断や競合では止まらず、`idle_ms` 後に再開します。権限不足や SQL の誤りなど、待っても直らないエラーでは終了します。
- 処理が `Err` を返すか時間切れになると再試行します。間隔は1秒から始まり、試行のたびに倍になって最大1時間です。実際の待ち時間は、その50〜100% の範囲でばらつきます。`worker.backoff(base_ms, max_ms)?` で変更できます。
- 1つの `run` は1件ずつ処理します。並行数を増やすには、プロセスを増やすか、`Task.join` で複数の `run` を動かします。
- cron などから起動する場合は `tehai.drain(worker, handler)` を使います。実行できるジョブがなくなると、処理した回数を返して終了します。

複数のサーバーで動かす場合は、時計を合わせてください。実行時刻と引き継ぎの期限は、各サーバーの時計で判断します。

## 失敗したジョブを扱う

| 関数 | 内容 |
| --- | --- |
| `queue.failed(limit, offset)` | 失敗したジョブの一覧。最後のエラーも含みます |
| `queue.retry(id)` | 試行回数を0に戻して、すぐ実行できる状態にします |
| `queue.discard(id)` | 失敗したジョブを削除します |
| `queue.purge(age_ms)` | 完了から `age_ms` を過ぎたジョブを削除します。自動では削除しません |
| `queue.counts()` | 状態ごとの件数 |

処理が返したエラーは、先頭の1,000文字まで DB に保存されます。パスワードやトークンをエラーに含めないでください。

## 対象外

- 管理画面
- 定期実行。`std.cron` との接続は今後の版で検討します
- ジョブの優先順位。必要なら別のキューに分けてください

## 開発

```sh
scripts/check.sh
scripts/check-jobs.sh sqlite
TEHAI_PG_PASSWORD=... scripts/check-jobs.sh postgres
```

PostgreSQL の検査には `psql` と、`127.0.0.1:5432` で動くサーバーが必要です。名前が `tehai` のロールと空のデータベースを使い、作成したテーブルは残ります。TLS を使う接続は検査していません。

## ライセンス

[MIT](LICENSE)
