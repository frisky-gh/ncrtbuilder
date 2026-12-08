# aq2 セッションプラグイン仕様

## 目的

Naemon の監視状態を alert group（以下 alertgroup）単位で収集・集約し、障害の発生から収束までを UUID 付きの「セッション」として管理する。

この文書は aq2 セッションプラグインの責務と設定を記述する。

## 実行環境と入出力

- 起動引数: `plugins/ncrtmaster_aq2 CONFDIR WORKDIR` の後に `cron`、`info UUID`、`history ALERTGROUP START END`、`update_event_history`、`open_sessions`、`resolve_sessions`、`rename_sessions`、`close_sessions`、`cleanup_event_history`、`show_sessions`、または `show_alertgroups` を指定する。`CONFDIR` は `pluginsconf` のルート。
- 設定ファイル: `$CONFDIR/session/aq2.reportrules`、`aq2.alertrules`。
- 監視データ: Naemon Livestatus の Unix socket `/var/cache/naemon/live` からホスト・サービス状態と performance data を取得する。
- 作業データ: UUID ごとのセッション情報、alertgroup ごとの現在状態、日付ごとのイベント履歴を `WORKDIR` 以下に保存し、ログを `aq2.log` に追記する。

## 収集と alertgroup への振り分け

起動ごとに Livestatus からホスト・サービス状態を読み取り、設定された alert ルールに従って alertgroup ごとのイベントスナップショットを作成する。状態は hard state（soft state の場合は直近の hard state）を使い、`OK`、`Warning`、`Critical`、`Unknown` に対応する。サービスは service group が設定されているものを対象とする。

Performance data は値と warning／critical 閾値を解析し、閾値を下回る／上回る項目を performance event として扱う。警告または危険の閾値を超えた項目には `Warning` または `Critical` と、`under_warn`／`over_warn`／`under_crit`／`over_crit` の別が記録される。

`aq2.alertrules` は `alert_of_host`、`alert_of_service`、`alert_of_perf` で種別と alertgroup を定義し、後続行に `変数名~ 正規表現` または `変数名!~ 正規表現` の条件を記述する。複数条件はすべて一致する必要がある。名前付き正規表現キャプチャは alertgroup 中の `<名前>` に展開できる。条件に一致しないイベントは予約 alertgroup `__Dropped__` に振り分けられる。Livestatus 読み込み時のエラーは `__NaemonLiveStatus__` に診断イベントとして記録される。

収集時点ごとの全イベントスナップショットを、`WORKDIR/aq2_event_history/<alertgroup>/YYYY-MM-DD.ndjson` に JSON Lines 形式で保存する。日付・タイムスタンプはサーバーのローカルタイムを使用し、各行にイベント内容と Unix time を記録する。同じ cron 分内に複数回実行された場合も、重複排除せず末尾に追記する。空のスナップショットも、イベント状態の解消を再現するために保存する。downsampling は行わない。

履歴保持日数は `aq2.reportrules` の alertgroup ルールで `EVENT_HISTORY_RETENTION_DAYS` として設定する（既定値 28 日）。期限切れデータは日付ファイル単位で削除するため、保持期限が含まれる日付のファイルはその日中の記録も保持する。

## セッションの状態遷移

alertgroup ごとに現在のセッション ID（UUID）を管理する。UUID ごとの lifecycle は次の3種類。

- **active**: 開始から `ALERT_INACTIVITY_TIMESPAN` 分以内の履歴にホストまたはサービスの hard `Warning`／`Critical` がある間、現在のUUIDを維持する。`SESSION_RENAMING_TIMESPAN` 分が経過すると旧UUIDを `renamed` にし、新しい `active` UUIDを作成する。
- **renamed**: 改名された旧UUID。`next_uuid` が次のUUIDを指す。改名時刻から `RENAMED_SESSION_RETENTION_TIMESPAN` 分が経過すると削除する。
- **resolved**: `ALERT_INACTIVITY_TIMESPAN` 分以内の履歴に hard `Warning`／`Critical` がなくなったセッション。解決時刻から `RESOLVED_SESSION_RETENTION_TIMESPAN` 分が経過すると削除する。

現在の `active` セッションがなく、上記の期間内に hard `Warning`／`Critical` があれば新しいセッションを開始する。performance event 単独では開始しない。解決と改名の両条件を満たす場合は解決を優先する。解決後の再発は新しいセッションになる。監視データの欠損は特別扱いせず、履歴にNGがなければ解決する。

各レコードの `creation_unixtime` はそのUUIDの作成時刻、`alert_started_unixtime` は開始判定で見つかった最初のNGスナップショット時刻で、改名後も引き継ぐ。`renamed_unixtime` は改名時刻、`alert_resolved_unixtime` は解決と判定した時刻である。解決時刻はNGが最後に観測された時刻とは異なる。すべてUnix秒で記録する。

`next_uuid` の参照先が先に削除される場合があり、最新UUIDまでたどれる保証はない。旧UUIDから次のUUIDが分かる間は、旧UUIDを知る第三者もその次のUUIDを参照できる可能性がある。

## 定期実行

`cron` は1分ごとの実行を想定する。イベント履歴の更新とセッション開始判定は毎回実行する。セッション解決・改名・削除判定は前回実行から570秒、イベント履歴のクリーンアップは3570秒経過した場合に実行し、実行時刻は `WORKDIR` 内の `aq2_timestamp_of_last_subcmd_<サブコマンド名>` の更新時刻で管理する。セッション情報を共有し、解決・改名・削除の順に処理してまとめて保存する。時刻記録ファイルがない場合は初回実行として実行する。判定は定期実行時に行うため、削除等は期限の直後とは限らない。

| 実行間隔 | サブコマンド |
|---|---|
| 常時 | `update_event_history`、`open_sessions` |
| 570秒以上 | `resolve_sessions`、`rename_sessions`、`close_sessions` |
| 3570秒以上 | `cleanup_event_history` |

`cron` は全体ロックを取得しないため、同じ `WORKDIR` を使う cron が重複して実行されないようにする。

## 設定

### レポートルール

`alert: 正規表現` で alertgroup に一致する設定ブロックを開始する。一致したブロックが複数ある場合、後の一致値でパラメーターを上書きする。

`aq2.reportrules` は `ALERT_INACTIVITY_TIMESPAN`（既定 30 分）、`SESSION_RENAMING_TIMESPAN`（既定 8640 分）、`RENAMED_SESSION_RETENTION_TIMESPAN`（既定 1440 分）、`RESOLVED_SESSION_RETENTION_TIMESPAN`（既定 43200 分）、`EVENT_HISTORY_RETENTION_DAYS`（既定 28 日）を設定する。各時間は正の整数で、日数以外の単位は分。一致する alertgroup ごとに上書きでき、保持期限は実行時の設定で判定する。旧設定 `SESSION_CLOSING_TIMESPAN` は使用できない。

### データディレクトリ

`WORKDIR` 内のデータは次のように配置する。

```text
WORKDIR/
├── aq2_session_info.ndjson
├── aq2_session_state/
│   └── <alertgroup>.json
└── aq2_event_history/
    └── <alertgroup>/
        └── YYYY-MM-DD.ndjson
```

- `aq2_session_info.ndjson` は UUID ごとのアラートセッション情報を1行1 JSONで保持する。セッション開始時には情報を追記し、改名・終了時には更新後の情報を UUID ごとに1行ずつ保存する。重複行が存在する場合は後の行を優先する。`info UUID` は該当する最新の行を返す。
- `aq2_session_state` はセッション処理用の現在状態を alertgroup ごとに保持する。中には `<alertgroup>.json` だけを置く。
- `aq2_event_history` は alertgroup ごとのディレクトリに分け、その中に日付単位のイベント履歴 NDJSON を保存する。これは `history` サブコマンドが参照するデータであり、セッション情報とは別に管理する。

旧形式のセッション情報は改名・解決時刻を復元できないため、自動移行せずエラーとして停止する。既存データの移行は別途必要。`show_sessions` は保持中の全 lifecycle のUUIDを列挙する。削除後のnotifyプロセス停止や公開ページ・画像の削除・認証は aq2 の責務外であり、別途対応が必要。イベント履歴は独立して削除されるため、セッションより先に期限切れとなり得る。

## 補足

- 設定例の一部とコード上の既定値には差があるため、実際の既定値は本仕様書の「コード上の既定値」を基準とする。
- alertgroup 名と正規表現は運用環境に合わせて設定する必要がある。
