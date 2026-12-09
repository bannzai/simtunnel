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

# 古いランタイムにも同名のデバイスがある一覧を返す（最新ランタイムの UDID を選ぶことを確かめるため）。
# bootstatus は boot-results の先頭行の状態 (無ければ Booted) を state に書き、Shutting Down は次に一覧を読むと Shutdown になる
cat >"${BIN_DIR}/xcrun" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >>"${TEST_LOG_DIR}/xcrun-calls"
case "$*" in
  "simctl list devices available --json")
    cat <<JSON
{"devices":{
  "com.apple.CoreSimulator.SimRuntime.iOS-26-2":[{"name":"iPhone 17","udid":"old-17"}],
  "com.apple.CoreSimulator.SimRuntime.iOS-26-5":[{"name":"iPhone 17","udid":"new-17"}$(cat "${TEST_LOG_DIR}/clones" 2>/dev/null || true)]
}}
JSON
    ;;
  "simctl list devices --json")
    state=$(cat "${TEST_LOG_DIR}/state" 2>/dev/null || echo Shutdown)
    printf '{"devices":{"r":[{"udid":"new-17","state":"%s"},{"udid":"clone-of-new-17","state":"%s"}]}}\n' "$state" "$state"
    # Shutting Down の次の状態は state-after の中身 (無ければ Shutdown)
    [ "$state" != "Shutting Down" ] || cat "${TEST_LOG_DIR}/state-after" 2>/dev/null >"${TEST_LOG_DIR}/state" || echo Shutdown >"${TEST_LOG_DIR}/state"
    ;;
  "simctl bootstatus "*)
    result=Booted
    if [ -s "${TEST_LOG_DIR}/boot-results" ]; then
      result=$(head -1 "${TEST_LOG_DIR}/boot-results")
      sed -i.bak 1d "${TEST_LOG_DIR}/boot-results"
    fi
    echo "$result" >"${TEST_LOG_DIR}/state"
    ;;
  "simctl clone "*)
    # 作った clone を次の一覧に載せる (2 回目の呼び出しが clone を作り直さないことを確かめるため)
    printf ',{"name":"%s","udid":"clone-of-%s"}' "${*:4}" "$3" >>"${TEST_LOG_DIR}/clones"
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
  rm -f "${LOG_DIR}/xcrun-calls" "${LOG_DIR}/github-env" "${LOG_DIR}/state" "${LOG_DIR}/state-after"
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

# workflow と同じく SKIP_BOOT=1 の後に起動の呼び出しをすると、1 回目に作った clone を作り直さずに使い、全台を起動する
cp "${LOG_DIR}/github-env" "${TEST_ROOT}/github-env-skip-boot"
run_boot "${REPO_ROOT}/runner/boot-simulator.sh" "iPhone 17" 2
! grep -q 'simctl clone' "${LOG_DIR}/xcrun-calls" || fail "2 回目の呼び出しで clone を作り直した"
grep -qx 'simctl bootstatus clone-of-new-17 -b' "${LOG_DIR}/xcrun-calls" || fail "2 回目の呼び出しで clone を起動していない"
diff -u "${TEST_ROOT}/github-env-skip-boot" "${LOG_DIR}/github-env" || fail "1 回目と 2 回目で書き出した UDID が違う"
: >"${LOG_DIR}/clones"

# SKIP_BOOT が 1 以外の値の時は起動する
run_boot SKIP_BOOT=0 "${REPO_ROOT}/runner/boot-simulator.sh" "iPhone 17"
grep -qx 'simctl bootstatus new-17 -b' "${LOG_DIR}/xcrun-calls" || fail "SKIP_BOOT=0 で起動していない"

# 無いデバイス名は、SKIP_BOOT=1 でも失敗して何も書き出さない
if run_boot SKIP_BOOT=1 "${REPO_ROOT}/runner/boot-simulator.sh" "iPhone 99" 2>/dev/null; then fail "無いデバイスで成功した"; fi
[ ! -s "${LOG_DIR}/github-env" ] || fail "無いデバイスで UDID を書き出した"

# 起動の直後に Shutting Down へ移った時は、Shutdown を待って起動し直し、成功する
printf '%s\n' "Shutting Down" >"${LOG_DIR}/boot-results"
run_boot "${REPO_ROOT}/runner/boot-simulator.sh" "iPhone 17" || fail "Shutting Down の後に起動し直して成功していない"
[ "$(grep -c '^simctl bootstatus new-17 -b$' "${LOG_DIR}/xcrun-calls")" = 2 ] || fail "Shutting Down の後に 1 回だけ起動し直していない"
printf '%s\n' "SIMULATOR_UDID=new-17" "SIMULATOR_UDIDS=new-17" | diff -u - "${LOG_DIR}/github-env" || fail "起動し直した時の書き出しが想定と違う"

# 2 回続けて Shutting Down になっても、3 回目で起動すれば成功する (上限の 3 回の内側の境界)
printf '%s\n' "Shutting Down" "Shutting Down" >"${LOG_DIR}/boot-results"
run_boot "${REPO_ROOT}/runner/boot-simulator.sh" "iPhone 17" || fail "3 回目の起動で成功していない"
[ "$(grep -c '^simctl bootstatus new-17 -b$' "${LOG_DIR}/xcrun-calls")" = 3 ] || fail "3 回目の起動の回数が想定と違う"

# 3 回とも Booted にならない時は、起動を 3 回で止めて失敗し、UDID を書き出さない
printf '%s\n' "Shutting Down" "Shutting Down" "Shutting Down" "Booted" >"${LOG_DIR}/boot-results"
if run_boot "${REPO_ROOT}/runner/boot-simulator.sh" "iPhone 17" 2>/dev/null; then fail "起動できないのに成功した"; fi
[ "$(grep -c '^simctl bootstatus new-17 -b$' "${LOG_DIR}/xcrun-calls")" = 3 ] || fail "起動を 3 回で止めていない"
[ ! -s "${LOG_DIR}/github-env" ] || fail "起動できないのに UDID を書き出した"

# 3 回目の起動の後の待ちの間に Booted になった時は、失敗せずに成功する
printf '%s\n' "Shutting Down" "Shutting Down" "Shutting Down" >"${LOG_DIR}/boot-results"
echo Booted >"${LOG_DIR}/state-after"
run_boot "${REPO_ROOT}/runner/boot-simulator.sh" "iPhone 17" || fail "3 回目の後の待ちで Booted になったのに失敗した"
printf '%s\n' "SIMULATOR_UDID=new-17" "SIMULATOR_UDIDS=new-17" | diff -u - "${LOG_DIR}/github-env" || fail "待ちで Booted になった時の書き出しが想定と違う"

echo "test-boot-simulator: PASS"
