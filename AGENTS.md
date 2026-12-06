# simtunnel

GitHub Actions の macOS Runner 上で iOS Simulator + WebDriverAgent を起動し、Tailscale 経由でローカルの Claude / Codex から操作・スクリーンショット取得するためのツール群。macOS アプリは Simulator ではなく runner の GUI セッションで直接動かし、操作レイヤーに WebDriverAgentMac を使う（設計は PROJECT.md「macOS アプリの操作（WebDriverAgentMac）」参照）。

## ドキュメント
- 設計・採用理由・実装フェーズの SSOT は PROJECT.md。設計に関わる変更をしたら同じ変更で PROJECT.md も更新する

## リポジトリのメモ
作業の前に索引 `documents/notes/README.md` を読み、読むべき場面に当たるメモの本文を読む。

@documents/notes/README.md

## 前提
- public リポジトリで運用する（macOS Runner 無料）。tailnet 内の実 IP 等の環境固有情報は、リポジトリにも run のログ・サマリにも書かない（参照: PROJECT.md「リポジトリ公開に耐える安全性」）
- Tailscale への認証は OIDC（workload identity federation）。GitHub Secrets は `TS_OIDC_CLIENT_ID` / `TS_OIDC_AUDIENCE`（識別子であり長期シークレットではない）
- WDA は無認証のため、到達経路は tailnet 内に限定する。公開トンネル（cloudflared / ngrok 等）へ変更する場合は PROJECT.md「リポジトリ公開に耐える安全性」の再検討とセットで行う（参照: PROJECT.md 設計判断）
- Secrets / OIDC を使う session 系 workflow のトリガーは `workflow_dispatch` のみとする（fork PR に Secrets を渡さないため）。Secrets を使わず `permissions: {}` の検査 workflow は `pull_request` で動かしてよい（対象の一覧と理由は PROJECT.md 設計判断）

## セッション操作
- `local/simtunnel` CLI を使う: `up <session> [--wait]` / `down <session>` / `list` / `status <session>` / `screenshot <session>` / `record <session>` / `record-download <session> <recordingId>`（オプションはスクリプト冒頭の使い方を参照）
- simctl を要する操作（起動引数付きの再起動・通知の合成・権限・ステータスバー・runner 側の録画）は `local/simtunnel agentd <session> <verb> '<JSON>'` で runner の agentd に送る（agentd はトークンの無い POST を拒否するため curl で直接送らない。動詞と引数の仕様は PROJECT.md「simtunnel-agentd」参照）
- 放置しても `duration_minutes`（既定 60 分）で自動終了する

## サンプルアプリ
- `iOSProject/`（SwiftUI + SwiftData）。セッション起動時に runner 上でビルドされ launch まで行われる。無効化は `gh workflow run` で `-f sample_app=false`
- deployment target が iOS 26.x のため runner の既定は macos-26（`session.yml` の `runner` input で変えられる）。デバイスは iPhone 17 系を使う

## 検証
- セッション疎通: `local/simtunnel status <session>` が HTTP 200 を返すこと
- スクリーンショット: `local/simtunnel screenshot <session>` で ./tmp に保存して Read する。`GET /screenshot` は DERP relay 経由だと 1 分超かかるため使わない（参照: PROJECT.md「Phase 1 実測」）
- 数秒で消える表示（通知バナー等）の確認: `local/simtunnel record <session>` で録画し、フレームを切り出して Read する。録画中は screenshot / preview を併用できない
- swipe・スクロール中の映像の確認: MJPEG は画面を動かしている間に止まるため、runner 側で録る。`local/simtunnel agentd <session> record/start` → 操作 → `record/stop` の後、`local/simtunnel record-download <session> <recordingId>` で mp4 を ./tmp に保存し、`ffprobe` で長さを確かめてからフレームを切り出して Read する
- agentd: `runner/test/test-agentd.py` が全て PASS すること。実セッションでは `http://simtunnel-<session>:8200/status` が HTTP 200 を返すこと

<!-- ai-review-config begin -->
<!--
このブロックは自動生成です。直接編集せず、テンプレートを更新してから再生成してください。
内容は AI コードレビュー時の挙動指示であり、コードベース自体への規約ではありません。
-->

## レビュー時の応答スタイル

- 応答は日本語で行う

## レビュー範囲外

以下は自動レビューで指摘しない (別の検出経路があるため):

- コンパイルエラー・型エラー (ローカル/CI のビルドで検出される)
- Lint/フォーマット違反 (リンター・フォーマッターで検出される)
<!-- ai-review-config end -->
