#!/bin/bash
# BUILD_PROJECT (.xcodeproj / .xcworkspace) を BUILD_SCHEME でビルドして Simulator に install / launch する。
# bundle id はビルド成果物の Info.plist から取得するため指定不要。
# BUILD_ONLY=1 の時は Simulator を使わず、BUILD_DEVICE の名前の Simulator 向けにビルドだけを行う
# （ビルドキャッシュを作る build-cache.yml 用。参照: PROJECT.md「アプリのビルドキャッシュ」）。
set -euo pipefail

if [ "${BUILD_ONLY:-}" = "1" ]; then
  DESTINATION="platform=iOS Simulator,name=${BUILD_DEVICE:?BUILD_DEVICE が未設定}"
else
  UDID="${SIMULATOR_UDID:?SIMULATOR_UDID が未設定}"
  DESTINATION="platform=iOS Simulator,id=${UDID}"
fi
PROJECT="${BUILD_PROJECT:?BUILD_PROJECT が未設定}"
SCHEME="${BUILD_SCHEME:?BUILD_SCHEME が未設定}"
CONFIGURATION="${BUILD_CONFIGURATION:-Debug}"
ROOT="${GITHUB_WORKSPACE:-$(pwd)}"
WORK="${RUNNER_TEMP:-$(pwd)/tmp}"
DD="${ROOT}/app-dd"
mkdir -p "$WORK"

case "$PROJECT" in
  *.xcworkspace) CONTAINER=(-workspace "${ROOT}/${PROJECT}") ;;
  *) CONTAINER=(-project "${ROOT}/${PROJECT}") ;;
esac

BUILD_ARGS=(
  "${CONTAINER[@]}"
  -scheme "$SCHEME"
  -destination "$DESTINATION"
  -derivedDataPath "$DD"
  -configuration "$CONFIGURATION"
)

if [[ "${BUILD_EXTRA_ARGS:-}" =~ [^[:space:]] ]]; then
  # shell として再評価せず、空白区切りの各要素を xcodebuild の argv として渡す。
  # glob 展開を無効にし、"*" 等が caller repo 内のファイル名へ置き換わることを防ぐ。
  set -f
  # shellcheck disable=SC2206
  EXTRA_ARGS=($BUILD_EXTRA_ARGS)
  set +f
  BUILD_ARGS+=("${EXTRA_ARGS[@]}")
fi
BUILD_ARGS+=(build)

# bash が毎秒進める変数。0 にしてからビルドの所要秒数として読む
SECONDS=0
xcodebuild "${BUILD_ARGS[@]}" >"${WORK}/app-build.log" 2>&1 || {
  echo "アプリのビルドに失敗。ログ末尾:" >&2
  tail -n 150 "${WORK}/app-build.log" >&2
  exit 1
}
# ビルドキャッシュが効いたかを run のログから読めるようにする（コンパイルの数が少ないほど復元した成果物が使われている）
echo "build: ${SECONDS} seconds, compile tasks: $(grep -c -E '^(SwiftCompile|CompileC) ' "${WORK}/app-build.log" || true)"

if [ "${BUILD_ONLY:-}" = "1" ]; then
  exit 0
fi

APP_PATH=$(find "${DD}/Build/Products/${CONFIGURATION}-iphonesimulator" -maxdepth 1 -name "*.app" -type d | head -1)
[ -n "$APP_PATH" ] || { echo "ビルド後に .app が見つからない" >&2; exit 1; }
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "${APP_PATH}/Info.plist")

# 起動引数は workflow の「入力を検証」step で文字種・個数・長さを絞ってある。値は public な run ログに出さない。
# 単語分割させるため意図的にクオートしない
# shellcheck disable=SC2086
for u in ${SIMULATOR_UDIDS:-$UDID}; do
  xcrun simctl install "$u" "$APP_PATH"
  echo "installed: ${APP_PATH} (${BUNDLE_ID}) -> ${u}"
  xcrun simctl launch "$u" "$BUNDLE_ID" ${LAUNCH_ARGS:-}
  echo "launched: ${BUNDLE_ID}${LAUNCH_ARGS:+ (with launch args)} -> ${u}"
done
