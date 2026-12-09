#!/bin/bash
# boot-simulator.sh を偽の xcrun で動かし、選んだ UDID の書き出しと、SKIP_BOOT=1 で起動しないことを確かめる
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TEST_ROOT="${REPO_ROOT}/tmp/test-boot-simulator.$$"
BIN_DIR="${TEST_ROOT}/bin"
LOG_DIR="${TEST_ROOT}/logs"

# テストの一時ディレクトリを消す（EXIT の trap で呼ぶ）
cleanup() {
  rm -rf -- "$TEST_ROOT"
}
trap cleanup EXIT

mkdir -p "$BIN_DIR" "$LOG_DIR"

# 古いランタイムにも同名のデバイスがある一覧を返す（最新ランタイムの UDID を選ぶことを確かめるため）
cat >"${BIN_DIR}/xcrun" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >>"${TEST_LOG_DIR}/xcrun-calls"
case "$*" in
  "simctl list devices available --json")
    cat <<'JSON'
{"devices":{
  "com.apple.CoreSimulator.SimRuntime.iOS-26-2":[{"name":"iPhone 17","udid":"old-17"}],
  "com.apple.CoreSimulator.SimRuntime.iOS-26-5":[{"name":"iPhone 17","udid":"new-17"}]
}}
JSON
    ;;
  "simctl clone "*)
    echo "clone-of-$3"
    ;;
esac
EOF
chmod +x "${BIN_DIR}/xcrun"

# 引数の理由を標準エラーに出してテストを失敗で終える
fail() {
  echo "test-boot-simulator: FAIL: $1" >&2
  exit 1
}

# boot-simulator.sh を偽の xcrun と空の GITHUB_ENV で動かす。引数は env に渡す変数とスクリプトの引数
run_boot() {
  rm -f "${LOG_DIR}/xcrun-calls" "${LOG_DIR}/github-env"
  : >"${LOG_DIR}/github-env"
  env -u SKIP_BOOT PATH="${BIN_DIR}:$PATH" TEST_LOG_DIR="$LOG_DIR" GITHUB_ENV="${LOG_DIR}/github-env" "$@" >/dev/null
}

# 既定: 最新ランタイムの台を起動し、UDID を書き出す
run_boot "${REPO_ROOT}/runner/boot-simulator.sh" "iPhone 17"
grep -qx 'simctl bootstatus new-17 -b' "${LOG_DIR}/xcrun-calls" || fail "既定で起動していない"
printf '%s\n' "SIMULATOR_UDID=new-17" "SIMULATOR_UDIDS=new-17" | diff -u - "${LOG_DIR}/github-env" || fail "既定の書き出しが想定と違う"

# SKIP_BOOT=1: 起動せず、既定と同じ UDID を書き出す（ビルドの向け先と、後で起動する台を同じにするため）
run_boot SKIP_BOOT=1 "${REPO_ROOT}/runner/boot-simulator.sh" "iPhone 17"
! grep -q 'bootstatus' "${LOG_DIR}/xcrun-calls" || fail "SKIP_BOOT=1 で起動した"
printf '%s\n' "SIMULATOR_UDID=new-17" "SIMULATOR_UDIDS=new-17" | diff -u - "${LOG_DIR}/github-env" || fail "SKIP_BOOT=1 の書き出しが想定と違う"

# SKIP_BOOT=1 と複数台: 2 台目の clone は作り、どの台も起動しない
run_boot SKIP_BOOT=1 "${REPO_ROOT}/runner/boot-simulator.sh" "iPhone 17" 2
grep -qx 'simctl clone new-17 iPhone 17 simtunnel-2' "${LOG_DIR}/xcrun-calls" || fail "SKIP_BOOT=1 で 2 台目を clone していない"
! grep -q 'bootstatus' "${LOG_DIR}/xcrun-calls" || fail "SKIP_BOOT=1 の複数台で起動した"
printf '%s\n' "SIMULATOR_UDID=new-17" "SIMULATOR_UDIDS=new-17 clone-of-new-17" | diff -u - "${LOG_DIR}/github-env" || fail "SKIP_BOOT=1 の複数台の書き出しが想定と違う"

# SKIP_BOOT が 1 以外の値の時は起動する
run_boot SKIP_BOOT=0 "${REPO_ROOT}/runner/boot-simulator.sh" "iPhone 17"
grep -qx 'simctl bootstatus new-17 -b' "${LOG_DIR}/xcrun-calls" || fail "SKIP_BOOT=0 で起動していない"

# 無いデバイス名は、SKIP_BOOT=1 でも失敗して何も書き出さない
if run_boot SKIP_BOOT=1 "${REPO_ROOT}/runner/boot-simulator.sh" "iPhone 99" 2>/dev/null; then fail "無いデバイスで成功した"; fi
[ ! -s "${LOG_DIR}/github-env" ] || fail "無いデバイスで UDID を書き出した"

echo "test-boot-simulator: PASS"
