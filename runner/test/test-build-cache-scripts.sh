#!/bin/bash
# build-cache-key.sh と should-save-build-cache.sh のテスト。xcodebuild は偽物に差し替える。
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TEST_ROOT="${REPO_ROOT}/tmp/test-build-cache-scripts.$$"
FAKE_BIN="${TEST_ROOT}/bin"

# テストが作った一時ディレクトリを消す
cleanup() {
  rm -rf -- "$TEST_ROOT"
}
trap cleanup EXIT

# 引数の理由を標準エラーに出してテストを失敗で終える
fail() {
  echo "test-build-cache-scripts: FAIL: $1" >&2
  exit 1
}

# 第 1 引数の実際の出力が第 2 引数の期待と違えば、第 3 引数の名前を付けて失敗で終える
assert_equal() {
  [ "$1" = "$2" ] || fail "$3: 期待 [$2] 実際 [$1]"
}

# 引数の文字列を出力する偽の xcodebuild を PATH の先頭に置く
install_fake_xcodebuild() {
  mkdir -p "$FAKE_BIN"
  printf '#!/bin/bash\nprintf "%%b" "%s"\n' "$1" >"${FAKE_BIN}/xcodebuild"
  chmod +x "${FAKE_BIN}/xcodebuild"
}

# 引数の環境変数で build-cache-key.sh を実行する
key() {
  env PATH="${FAKE_BIN}:${PATH}" "$@" bash "${REPO_ROOT}/runner/build-cache-key.sh"
}

# 引数の環境変数で should-save-build-cache.sh を実行する
should_save() {
  env "$@" bash "${REPO_ROOT}/runner/should-save-build-cache.sh"
}

# --- build-cache-key.sh ---
install_fake_xcodebuild 'Xcode 26.6\nBuild version 17F42\n'
assert_equal "$(key KEY_PREFIX=app-dd-App-Debug COMMIT_SHA=abc123)" \
  "restore-prefix=app-dd-App-Debug-Xcode.26.6_Build.version.17F42_-
key=app-dd-App-Debug-Xcode.26.6_Build.version.17F42_-abc123" "キーと復元の先頭"

# Xcode の版が違えば、復元の先頭も違う（違う版の成果物を復元しない）
install_fake_xcodebuild 'Xcode 27.0\nBuild version 18A1\n'
assert_equal "$(key KEY_PREFIX=app-dd-App-Debug COMMIT_SHA=abc123 | head -1)" \
  "restore-prefix=app-dd-App-Debug-Xcode.27.0_Build.version.18A1_-" "Xcode の版が違う時の復元の先頭"

# 入力が欠けた時と、Xcode の版を読めない時は、キーを出さずに失敗する
if key KEY_PREFIX= COMMIT_SHA=abc123 >/dev/null 2>&1; then fail "KEY_PREFIX が空で成功した"; fi
if key KEY_PREFIX=app COMMIT_SHA= >/dev/null 2>&1; then fail "COMMIT_SHA が空で成功した"; fi
install_fake_xcodebuild ''
if OUTPUT=$(key KEY_PREFIX=app COMMIT_SHA=abc123 2>/dev/null); then fail "Xcode の版が空で成功した"; fi
assert_equal "${OUTPUT:-}" "" "Xcode の版が空の時の出力"

# --- should-save-build-cache.sh ---
assert_equal "$(should_save REF=refs/heads/main DEFAULT_BRANCH=main CACHE_HIT=false)" "save=true" "デフォルトブランチで未保存"
assert_equal "$(should_save REF=refs/heads/main DEFAULT_BRANCH=main CACHE_HIT=)" "save=true" "デフォルトブランチで cache-hit が空 (キャッシュが 1 つも無い時の actions/cache の出力)"
assert_equal "$(should_save REF=refs/heads/develop DEFAULT_BRANCH=develop CACHE_HIT=false)" "save=true" "デフォルトブランチが main 以外"
assert_equal "$(should_save REF=refs/heads/main DEFAULT_BRANCH=main CACHE_HIT=true)" "save=false" "デフォルトブランチで同じキーが既にある"
assert_equal "$(should_save REF=refs/heads/feature DEFAULT_BRANCH=main CACHE_HIT=false)" "save=false" "デフォルトブランチ以外"
assert_equal "$(should_save REF=refs/heads/feature DEFAULT_BRANCH=main CACHE_HIT=true)" "save=false" "デフォルトブランチ以外で同じキーが既にある"
assert_equal "$(should_save REF=refs/heads/main-2 DEFAULT_BRANCH=main CACHE_HIT=false)" "save=false" "デフォルトブランチの名前で始まる別のブランチ"
assert_equal "$(should_save REF=refs/tags/main DEFAULT_BRANCH=main CACHE_HIT=false)" "save=false" "デフォルトブランチと同じ名前の tag"
if should_save REF= DEFAULT_BRANCH=main >/dev/null 2>&1; then fail "REF が空で成功した"; fi
if should_save REF=refs/heads/main DEFAULT_BRANCH= >/dev/null 2>&1; then fail "DEFAULT_BRANCH が空で成功した"; fi

echo "test-build-cache-scripts: PASS"
