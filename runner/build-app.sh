#!/bin/bash
# BUILD_PROJECT (.xcodeproj / .xcworkspace) を BUILD_SCHEME で SIMULATOR_UDID の Simulator 向けにビルドする。
# Simulator は起動していなくてよい。ビルドした .app のパスを BUILT_APP_PATH として GITHUB_ENV に書き出し、
# install / launch は install-built-app.sh が行う
# （ビルドを Simulator の起動の前に行うため分けている。参照: PROJECT.md「アプリのビルドキャッシュ」）。
set -euo pipefail

UDID="${SIMULATOR_UDID:?SIMULATOR_UDID が未設定}"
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
  -destination "platform=iOS Simulator,id=${UDID}"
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

APP_PATH=$(find "${DD}/Build/Products/${CONFIGURATION}-iphonesimulator" -maxdepth 1 -name "*.app" -type d | head -1)
[ -n "$APP_PATH" ] || { echo "ビルド後に .app が見つからない" >&2; exit 1; }
echo "BUILT_APP_PATH=${APP_PATH}" >> "${GITHUB_ENV:-/dev/null}"
