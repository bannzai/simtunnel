#!/bin/bash
# build-app.sh がビルドした .app を SIMULATOR_UDIDS（無ければ SIMULATOR_UDID）の各 Simulator に install / launch する。
# bundle id はビルド成果物の Info.plist から取得するため指定不要。
set -euo pipefail

: "${SIMULATOR_UDID:?SIMULATOR_UDID が未設定}"

# 置き場所と configuration の既定は build-app.sh と同じ（GITHUB_WORKSPACE の無い手元の実行はカレントを workspace とし、
# configuration は session.yml の build_configuration の既定の Debug）
APP_PATH=$(find "${GITHUB_WORKSPACE:-$(pwd)}/app-dd/Build/Products/${BUILD_CONFIGURATION:-Debug}-iphonesimulator" -maxdepth 1 -name "*.app" -type d | head -1)
[ -n "$APP_PATH" ] || { echo "ビルド後に .app が見つからない" >&2; exit 1; }
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "${APP_PATH}/Info.plist")

# 起動引数は workflow の「入力を検証」step で文字種・個数・長さを絞ってある。値は public な run ログに出さない。
# 単語分割させるため意図的にクオートしない
# shellcheck disable=SC2086
for u in ${SIMULATOR_UDIDS:-$SIMULATOR_UDID}; do
  xcrun simctl install "$u" "$APP_PATH"
  echo "installed: ${APP_PATH} (${BUNDLE_ID}) -> ${u}"
  xcrun simctl launch "$u" "$BUNDLE_ID" ${LAUNCH_ARGS:-}
  echo "launched: ${BUNDLE_ID}${LAUNCH_ARGS:+ (with launch args)} -> ${u}"
done
