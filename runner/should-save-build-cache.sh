#!/bin/bash
# ビルドキャッシュを保存するかを決める（actions/build-cache-save が呼ぶ。参照: PROJECT.md「アプリのビルドキャッシュ」）。
# 保存するのは、デフォルトブランチの run で、同じキーのキャッシュをまだ復元していない時だけ。
# デフォルトブランチ以外で保存したキャッシュはそのブランチからしか読めず、リポジトリごとの容量を埋めるため保存しない。
# 環境変数: REF（run の完全な参照名。ブランチなら refs/heads/<名前>）、DEFAULT_BRANCH（リポジトリのデフォルトブランチ名）、
#           CACHE_HIT（build-cache-restore の outputs.cache-hit。"true" なら同じキーが既にある）
# 標準出力（GITHUB_OUTPUT に足す形）: save=true または save=false
# 何度実行しても同じ出力になる。
set -euo pipefail

REF="${REF:?REF が未設定}"
DEFAULT_BRANCH="${DEFAULT_BRANCH:?DEFAULT_BRANCH が未設定}"

if [ "$REF" = "refs/heads/${DEFAULT_BRANCH}" ] && [ "${CACHE_HIT:-}" != "true" ]; then
  echo "save=true"
else
  echo "save=false"
fi
