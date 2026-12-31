---
title: 導入と最小構成
description: Tehai をプロジェクトに追加し、DB スキーマとホストポリシーを整えて最初のジョブを登録・実行するまでの手順。
---

Tehai（手配）は、Shiki Edition 2026 向けの永続ジョブキューライブラリです。専用のブローカーを増やさず、既存の SQLite または PostgreSQL をそのままキューの保存先として使います。

## 前提条件

- Shiki CLI 0.14.1 以降（Edition 2026）
- SQLite または PostgreSQL データベース
- ネイティブビルドで SQLite を使う場合は [shiki-lang #1064](https://github.com/ks250206/shiki-lang/issues/1064) の修正を含む Shiki ツールチェーンが必要です。

## 依存関係を追加する

アプリと同じ親ディレクトリに `tehai` リポジトリを配置し、`shiki add` で追加します。

```sh
shiki add tehai --path ../tehai
```

`shiki.toml` には次のように記述されます。

```toml
[package]
name = "my-app"
version = "0.1.0"
edition = "2026"

[dependencies]
tehai = { path = "../tehai" }
```

## DB テーブルとホストポリシーを用意する

Shiki のデータベース機能では、実行する SQL をあらかじめホストポリシーの `statements` に登録します。Tehai を使うには、次の 2 点をアプリ側で組み込みます。

| 用意するもの | SQLite | PostgreSQL |
| --- | --- | --- |
| `tehai_jobs` テーブルとインデックスの DDL（マイグレーションに適用） | `tehai.sqlite_schema()` | `tehai.postgres_schema()` |
| ホストポリシーの `statements` に追加する名前付き SQL 一覧 | `tehai.sqlite_statements()` | `tehai.postgres_statements()` |

次の例のように、セットアップ用サブコマンドからポリシー JSON とスキーマ DDL を生成すると、アプリ固有の SQL とまとめて管理できます（リポジトリの `examples/orders/src/setup.shiki` も同じ構成です）。

```shiki
import std.serde
import tehai

pub fn generate_setup(postgres: Bool) -> String {
  let mark = if postgres { "$" } else { "?" }
  let mut statements = if postgres {
    tehai.postgres_statements()
  } else {
    tehai.sqlite_statements()
  }
  statements = statements.push(("order_add", "INSERT INTO orders(number) VALUES (" + mark + "1)"))

  let mut entries: Array[(String, serde.Value)] = []
  for (name, sql) in statements {
    entries = entries.push((name, serde.Text(sql)))
  }

  let target = if postgres {
    [
      ("driver", serde.Text("postgres")),
      ("address", serde.Text("127.0.0.1:5432")),
      ("user", serde.Text("tehai")),
      ("database", serde.Text("tehai")),
      ("password_env", serde.Text("TEHAI_PG_PASSWORD")),
    ]
  } else {
    [
      ("driver", serde.Text("sqlite")),
      ("path", serde.Text("app.sqlite3")),
      ("read_only", serde.Bool(false)),
    ]
  }

  let grant = serde.Object(target.push(("statements", serde.Object(entries))))
  let policy = serde.stringify_json(serde.Object([("databases", serde.Object([("app", grant)]))]))
  let schema = if postgres { tehai.postgres_schema() } else { tehai.sqlite_schema() }

  policy + "\n" + schema
}
```

SQLite では `read_only` を `false` に設定してください。また、ホストポリシーで登録する DB 名（上の例では `"app"`）が、`tehai.queue("app", ...)` の第 1 引数と一致している必要があります。

## 最小の登録と実行

スキーマ適用とポリシー設定ができたら、`tehai.queue` でキューを開き、ジョブを登録してワーカーで処理します。

```shiki
import std.db
import tehai

async fn handle_mail(job: tehai.Job) -> Result[Unit, String] effects { Async, Console } {
  println("ジョブ処理: id=" + job.id.to_string() + " payload=" + job.payload)
  Ok(())
}

async fn main() -> Result[Unit, String] effects { Async, Clock, Console, Database } {
  // ホストポリシーの DB 名 "app" とキュー名 "mail" を指定
  let queue = tehai.queue("app", "mail")?

  // ジョブを 1 件登録する
  let id = (await queue.push(tehai.job("{\"order\":1}"))).map_err(db.describe)?
  println("登録完了: " + id.unwrap_or(0).to_string())

  // 1 回の試行を最大 30 秒に制限したワーカーを作り、未処理ジョブをすべて処理する
  let worker = tehai.worker(queue, 30000)?
  let processed = (await tehai.drain(worker, handle_mail)).map_err(db.describe)?
  println("処理件数: " + processed.to_string())
  Ok(())
}
```

常駐ワーカーとして動かし続ける場合は `tehai.drain` の代わりに `tehai.run(worker, 1000, handle_mail)` を使います。

## 同梱サンプルを動かす

`tehai` リポジトリには、注文の登録と確認メール処理を組み合わせたサンプル（`examples/orders/`）が含まれています。Bash と `sqlite3` CLI があれば、一時ディレクトリの DB でそのまま動作を確認できます。

```sh
git clone https://github.com/ks250206/tehai.git
cd tehai
scripts/check-jobs.sh sqlite
```

このスクリプトは次を自動で検証します。

1. `verify` シナリオで、トランザクション登録、遅延実行、重複防止キー、再試行、時間切れ、引き継ぎ、ポーリング動作を確認
2. 120 件の注文とジョブを同一トランザクションで登録
3. 1 プロセスがジョブを 1 件取得して完了せずに終了（`vanish`）
4. 3 つのワーカープロセスを同時に起動し、期限切れになった 1 件の引き継ぎを含め全 120 件が重複なく 1 回ずつ保存されたことを確認

## 次のステップ

- 業務データとの同一トランザクション登録や重複防止キーの設計は[ジョブの投入とキュー設計](../queue/)へ
- リース期限と引き継ぎ、二重保存を防ぐ `finish_in` の使い方は[ワーカーの実行と引き継ぎ](../worker/)へ
- 再試行間隔、失敗ジョブの再実行、SQLite / PostgreSQL の運用は[再試行・失敗管理と DB 運用](../retries-and-db/)へ
