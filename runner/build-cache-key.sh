#!/bin/bash
# ビルドキャッシュのキーを決める（actions/build-cache-restore が呼ぶ。参照: PROJECT.md「アプリのビルドキャッシュ」）。
# Xcode の版が違う成果物は使えないため、キーに xcodebuild -version の出力を含める。
# 環境変数: KEY_PREFIX（ビルドの種類ごとの先頭）、COMMIT_SHA（ビルドする commit）
# 標準出力（GITHUB_OUTPUT に足す形）:
#   key=<KEY_PREFIX>-<Xcode の版>-<COMMIT_SHA>   この commit の成果物のキー
#   restore-prefix=<KEY_PREFIX>-<Xcode の版>-    同じ commit のキャッシュが無い時に、最も新しいキャッシュを探す先頭
# 何度実行しても同じ出力になる。
set -euo pipefail

KEY_PREFIX="${KEY_PREFIX:?KEY_PREFIX が未設定}"
COMMIT_SHA="${COMMIT_SHA:?COMMIT_SHA が未設定}"

XCODE_VERSION=$(xcodebuild -version | tr '\n' '_' | tr ' ' '.')
[ -n "$XCODE_VERSION" ] || {
  echo "xcodebuild -version が空" >&2
  exit 1
}

echo "restore-prefix=${KEY_PREFIX}-${XCODE_VERSION}-"
echo "key=${KEY_PREFIX}-${XCODE_VERSION}-${COMMIT_SHA}"
