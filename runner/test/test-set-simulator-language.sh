#!/bin/bash
# runner/set-simulator-language.sh の入力の検証と、Simulator への設定の呼び出しを xcrun の偽物で確かめる
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TEST_ROOT="${REPO_ROOT}/tmp/test-set-simulator-language.$$"
BIN_DIR="${TEST_ROOT}/bin"
LOG_DIR="${TEST_ROOT}/logs"

# テスト用の一時ディレクトリを消す（EXIT の trap から呼ぶ）
cleanup() {
  rm -rf -- "$TEST_ROOT"
}
trap cleanup EXIT

mkdir -p "$BIN_DIR" "$LOG_DIR"

cat >"${BIN_DIR}/xcrun" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >>"${TEST_LOG_DIR}/xcrun-calls"
# XCRUN_FAIL_ON と引数の全体が一致した呼び出しだけ失敗させる（失敗した外部呼び出しのテスト用）
if [ "$*" = "${XCRUN_FAIL_ON:-}" ]; then
  exit 1
fi
EOF
chmod +x "${BIN_DIR}/xcrun"

# run_script <言語> <地域> <引数...>: スクリプトを実行し、終了コードを ${LOG_DIR}/status に書く
run_script() {
  rm -f "${LOG_DIR:?}"/*
  touch "${LOG_DIR}/xcrun-calls"
  set +e
  env \
    PATH="${BIN_DIR}:$PATH" \
    TEST_LOG_DIR="$LOG_DIR" \
    XCRUN_FAIL_ON="${XCRUN_FAIL_ON:-}" \
    DEVICE_LANGUAGE="$1" \
    DEVICE_LOCALE="$2" \
    "${REPO_ROOT}/runner/set-simulator-language.sh" "${@:3}" >"${LOG_DIR}/output" 2>&1
  echo $? >"${LOG_DIR}/status"
  set -e
}

# fail <理由>: 理由とスクリプトの出力を標準エラーに出して exit 1 する
fail() {
  echo "test-set-simulator-language: FAIL: $1" >&2
  cat "${LOG_DIR}/output" >&2
  exit 1
}

# assert_status <期待する終了コード>: 直前の run_script の終了コードを確かめる
assert_status() {
  [ "$(cat "${LOG_DIR}/status")" = "$1" ] || fail "終了コードが $1 でない（$(cat "${LOG_DIR}/status")）"
}

# 直前の run_script が xcrun を 1 回も呼んでいないことを確かめる
assert_no_xcrun() {
  [ ! -s "${LOG_DIR}/xcrun-calls" ] || fail "xcrun が呼ばれた: $(cat "${LOG_DIR}/xcrun-calls")"
}

# 両方空: 検証も apply も成功し、Simulator に触れない（入力を渡さないセッションは今と同じ）
run_script "" "" validate
assert_status 0
run_script "" "" apply sim-1
assert_status 0
assert_no_xcrun

# 正しい値: validate は成功し、xcrun を呼ばない
run_script zh-Hans zh_Hans_CN validate
assert_status 0
assert_no_xcrun

# 不正な値: validate・apply とも非 0 で終わり、Simulator に触れず、値をログに出さない
for invalid in "-array" "de DE" 'de;id' '$(id)' "de/DE" "" "abcdefghijklmnopqrstuvwxyz0123456"; do
  for mode in validate apply; do
    run_script "$invalid" de_DE "$mode" sim-1
    [ "$invalid" = "" ] && expected_message="両方指定" || expected_message="device_language が不正"
    assert_status 1
    assert_no_xcrun
    grep -qF "$expected_message" "${LOG_DIR}/output" || fail "「${invalid}」の拒否の理由が出ていない"
    if [ -n "$invalid" ] && grep -qF -- "$invalid" "${LOG_DIR}/output"; then
      fail "拒否した値「${invalid}」がログに出た"
    fi
  done
done
run_script de "-string" validate
assert_status 1
grep -qF "device_locale が不正" "${LOG_DIR}/output" || fail "device_locale の拒否の理由が出ていない"
run_script de "" validate
assert_status 1

# 32 文字は通り、33 文字は拒否する（境界値）
run_script abcdefghijklmnopqrstuvwxyz012345 de_DE validate
assert_status 0

# 正しい値と複数台: 全台に言語と地域を書き、全台を起動し直す
run_script de de_DE apply sim-1 sim-2
assert_status 0
cat >"${LOG_DIR}/expected-calls" <<'EOF'
simctl spawn sim-1 defaults write -g AppleLanguages -array de
simctl spawn sim-1 defaults write -g AppleLocale -string de_DE
simctl shutdown sim-1
simctl bootstatus sim-1 -b
simctl spawn sim-2 defaults write -g AppleLanguages -array de
simctl spawn sim-2 defaults write -g AppleLocale -string de_DE
simctl shutdown sim-2
simctl bootstatus sim-2 -b
EOF
diff -u "${LOG_DIR}/expected-calls" "${LOG_DIR}/xcrun-calls" >"${LOG_DIR}/diff" || fail "xcrun の呼び出しが期待と違う: $(cat "${LOG_DIR}/diff")"

# xcrun が失敗したら、そこで止まって非 0 で終わり、後続の呼び出し・次の台の処理・完了の出力をしない
# （設定されないままセッションが開くのを防ぐ）
for failing_call in \
  "simctl spawn sim-1 defaults write -g AppleLanguages -array de" \
  "simctl spawn sim-1 defaults write -g AppleLocale -string de_DE" \
  "simctl shutdown sim-1" \
  "simctl bootstatus sim-1 -b"; do
  XCRUN_FAIL_ON="$failing_call" run_script de de_DE apply sim-1 sim-2
  assert_status 1
  [ "$(tail -1 "${LOG_DIR}/xcrun-calls")" = "$failing_call" ] || fail "「${failing_call}」の失敗の後も xcrun が呼ばれた: $(cat "${LOG_DIR}/xcrun-calls")"
  ! grep -q "sim-2" "${LOG_DIR}/xcrun-calls" || fail "「${failing_call}」の失敗の後に 2 台目を処理した"
  ! grep -qF "language set:" "${LOG_DIR}/output" || fail "「${failing_call}」の失敗の後に完了の出力が出た"
done
# 2 台目の失敗でも非 0 で終わる（1 台目の完了の出力は出てよい）
XCRUN_FAIL_ON="simctl bootstatus sim-2 -b" run_script de de_DE apply sim-1 sim-2
assert_status 1
grep -qF "language set: de / de_DE -> sim-1" "${LOG_DIR}/output" || fail "1 台目の完了の出力が無い"
! grep -qF -- "-> sim-2" "${LOG_DIR}/output" || fail "失敗した 2 台目の完了の出力が出た"

# 値があるのに UDID が無い apply は失敗する
run_script de de_DE apply
assert_status 1
assert_no_xcrun

# 不明なモード
run_script de de_DE set sim-1
assert_status 1
assert_no_xcrun

echo "test-set-simulator-language: PASS"
