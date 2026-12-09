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

# --- 一時的な計測 (issue #95 の原因の特定用。PR では消す) ---
diag_now() { python3 -c 'import time;print("%.3f"%time.time())'; }
{
  echo "[diag] xcode-select -p: $(xcode-select -p)"
  echo "[diag] DEVELOPER_DIR=${DEVELOPER_DIR:-}"
  echo "[diag] 動いている関連プロセス:"
  ps -axo pid,etime,command | grep -i -e xcodebuild -e simctl -e CoreSimulator -e launchd_sim -e SimulatorTrampoline -e IDE | grep -v grep | cut -c1-200
} >&2
diag_t0=$(diag_now)
xcodebuild -version > "${RUNNER_TEMP:-/tmp}/xcv.txt" 2> "${RUNNER_TEMP:-/tmp}/xcv.err" &
diag_pid=$!
(
  for s in 5 30 90; do
    sleep $(( s - ${prev:-0} )); prev=$s
    if kill -0 "$diag_pid" 2>/dev/null; then
      echo "[diag] ${s}s 経過しても xcodebuild -version (pid $diag_pid) が終わっていない。sample を取る" >&2
      sample "$diag_pid" 3 -mayDie -file "${RUNNER_TEMP:-/tmp}/sample-$s.txt" >/dev/null 2>&1 || true
      grep -v '^ *$' "${RUNNER_TEMP:-/tmp}/sample-$s.txt" | sed -n '1,400p' >&2 || true
      echo "[diag] 子プロセス:" >&2; pgrep -lP "$diag_pid" >&2 || true
    fi
  done
) &
diag_sampler=$!
wait "$diag_pid"
diag_t1=$(diag_now)
kill "$diag_sampler" 2>/dev/null || true
echo "[diag] xcodebuild -version: $(python3 -c "print('%.3f'%($diag_t1-$diag_t0))") 秒" >&2
echo "[diag] stderr:" >&2; cat "${RUNNER_TEMP:-/tmp}/xcv.err" >&2
diag_t2=$(diag_now); xcodebuild -version >/dev/null 2>&1; diag_t3=$(diag_now)
echo "[diag] 2 回目の xcodebuild -version: $(python3 -c "print('%.3f'%($diag_t3-$diag_t2))") 秒" >&2
# --- 計測ここまで ---
XCODE_VERSION=$(cat "${RUNNER_TEMP:-/tmp}/xcv.txt" | tr '\n' '_' | tr ' ' '.')
[ -n "$XCODE_VERSION" ] || {
  echo "xcodebuild -version が空" >&2
  exit 1
}

echo "restore-prefix=${KEY_PREFIX}-${XCODE_VERSION}-"
echo "key=${KEY_PREFIX}-${XCODE_VERSION}-${COMMIT_SHA}"
