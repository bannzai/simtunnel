#!/bin/bash
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TEST_ROOT="${REPO_ROOT}/tmp/test-build-app.$$"
BIN_DIR="${TEST_ROOT}/bin"
WORKSPACE="${TEST_ROOT}/workspace"
RUNNER_TEMP_DIR="${TEST_ROOT}/runner-temp"
LOG_DIR="${TEST_ROOT}/logs"

cleanup() {
  rm -rf -- "$TEST_ROOT"
}
trap cleanup EXIT

mkdir -p "$BIN_DIR" "$WORKSPACE" "$RUNNER_TEMP_DIR" "$LOG_DIR"
touch "$WORKSPACE/App.xcodeproj"

cat >"${BIN_DIR}/xcodebuild" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$@" >"${TEST_LOG_DIR}/xcodebuild-args"

DERIVED_DATA=""
CONFIGURATION="Debug"
while [ "$#" -gt 0 ]; do
  case "$1" in
    -derivedDataPath)
      DERIVED_DATA=$2
      shift 2
      ;;
    -configuration)
      CONFIGURATION=$2
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done

APP_DIR="${DERIVED_DATA}/Build/Products/${CONFIGURATION}-iphonesimulator/App.app"
mkdir -p "$APP_DIR"
cat >"${APP_DIR}/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.App</string></dict></plist>
PLIST
EOF

cat >"${BIN_DIR}/xcrun" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >>"${TEST_LOG_DIR}/xcrun-calls"
EOF

chmod +x "${BIN_DIR}/xcodebuild" "${BIN_DIR}/xcrun"

run_build() {
  rm -f "${LOG_DIR}/xcodebuild-args" "${LOG_DIR}/xcrun-calls"
  env \
    -u BUILD_EXTRA_ARGS \
    PATH="${BIN_DIR}:$PATH" \
    TEST_LOG_DIR="$LOG_DIR" \
    GITHUB_WORKSPACE="$WORKSPACE" \
    RUNNER_TEMP="$RUNNER_TEMP_DIR" \
    SIMULATOR_UDID="simulator-1" \
    BUILD_PROJECT="App.xcodeproj" \
    BUILD_SCHEME="App" \
    BUILD_CONFIGURATION="Debug" \
    "$@" \
    "${REPO_ROOT}/runner/build-app.sh" >/dev/null
}

assert_xcodebuild_args() {
  local expected=$1
  diff -u "$expected" "${LOG_DIR}/xcodebuild-args"
}

run_build
cat >"${TEST_ROOT}/expected-without-extra-args" <<EOF
-project
${WORKSPACE}/App.xcodeproj
-scheme
App
-destination
platform=iOS Simulator,id=simulator-1
-derivedDataPath
${WORKSPACE}/app-dd
-configuration
Debug
build
EOF
assert_xcodebuild_args "${TEST_ROOT}/expected-without-extra-args"

run_build BUILD_EXTRA_ARGS=$' \t\n '
assert_xcodebuild_args "${TEST_ROOT}/expected-without-extra-args"

run_build BUILD_EXTRA_ARGS="-skipPackagePluginValidation COMPILER_INDEX_STORE_ENABLE=NO"
cat >"${TEST_ROOT}/expected-with-extra-args" <<EOF
-project
${WORKSPACE}/App.xcodeproj
-scheme
App
-destination
platform=iOS Simulator,id=simulator-1
-derivedDataPath
${WORKSPACE}/app-dd
-configuration
Debug
-skipPackagePluginValidation
COMPILER_INDEX_STORE_ENABLE=NO
build
EOF
assert_xcodebuild_args "${TEST_ROOT}/expected-with-extra-args"

# 引数の理由を標準エラーに出してテストを失敗で終える
fail() {
  echo "test-build-app: FAIL: $1" >&2
  exit 1
}

# ビルドだけを行い、install / launch しない（Simulator の起動の前に動かすため）
[ ! -e "${LOG_DIR}/xcrun-calls" ] || fail "build-app.sh が simctl を呼んだ"

# install-built-app.sh を偽の xcrun で動かす。引数は env に渡す変数。simctl の呼び出しを xcrun-calls に記録する
run_install() {
  rm -f "${LOG_DIR}/xcrun-calls"
  env \
    -u SIMULATOR_UDIDS \
    PATH="${BIN_DIR}:$PATH" \
    TEST_LOG_DIR="$LOG_DIR" \
    GITHUB_WORKSPACE="$WORKSPACE" \
    SIMULATOR_UDID="simulator-1" \
    BUILD_CONFIGURATION="Debug" \
    "$@" \
    "${REPO_ROOT}/runner/install-built-app.sh" >/dev/null
}

# install-built-app.sh: build-app.sh がビルドした .app を渡した Simulator に install / launch する
run_install
printf '%s\n' \
  "simctl install simulator-1 ${WORKSPACE}/app-dd/Build/Products/Debug-iphonesimulator/App.app" \
  "simctl launch simulator-1 com.example.App" >"${TEST_ROOT}/expected-install-one"
diff -u "${TEST_ROOT}/expected-install-one" "${LOG_DIR}/xcrun-calls" || fail "1 台への install / launch が想定と違う"

# 複数台では SIMULATOR_UDIDS の各台に行い、起動引数を launch に渡す
run_install SIMULATOR_UDIDS="simulator-1 simulator-2" LAUNCH_ARGS="-UITEST 1"
printf '%s\n' \
  "simctl install simulator-1 ${WORKSPACE}/app-dd/Build/Products/Debug-iphonesimulator/App.app" \
  "simctl launch simulator-1 com.example.App -UITEST 1" \
  "simctl install simulator-2 ${WORKSPACE}/app-dd/Build/Products/Debug-iphonesimulator/App.app" \
  "simctl launch simulator-2 com.example.App -UITEST 1" >"${TEST_ROOT}/expected-install-two"
diff -u "${TEST_ROOT}/expected-install-two" "${LOG_DIR}/xcrun-calls" || fail "複数台への install / launch が想定と違う"

# ビルドしていない configuration の .app は無いため、install せずに失敗する
if run_install BUILD_CONFIGURATION=Release 2>/dev/null; then fail ".app が無いのに install が成功した"; fi
[ ! -e "${LOG_DIR}/xcrun-calls" ] || fail ".app が無いのに simctl を呼んだ"

# 向け先の Simulator が無い時は、ビルドを始めずに失敗する
if run_build SIMULATOR_UDID= 2>/dev/null; then fail "SIMULATOR_UDID 無しのビルドが成功した"; fi
[ ! -e "${LOG_DIR}/xcodebuild-args" ] || fail "SIMULATOR_UDID 無しでビルドを始めた"

echo "test-build-app: PASS"
