#!/bin/bash
# 起動済みの iOS Simulator の端末の言語 (AppleLanguages) と地域 (AppleLocale) を設定し、
# 設定を読ませるために Simulator を起動し直す。WDA の起動前に呼ぶ（参照: PROJECT.md「端末の言語を caller から渡す」）。
#
# 使い方:
#   set-simulator-language.sh validate          入力の検証だけを行う（Simulator を起動する前に呼ぶ）
#   set-simulator-language.sh apply <udid>...   検証した上で、各 Simulator に設定して起動し直す
# 入力: 環境変数 DEVICE_LANGUAGE（例: de / ko / zh-Hans）と DEVICE_LOCALE（例: de_DE）。
#   両方空なら何もしない（既定の英語のまま）。片方だけの指定は不正として扱う。
#
# 冪等: 同じ値を書き直して起動し直すだけなので、何度呼んでも結果は同じになる。
set -euo pipefail

# 値は `xcrun simctl spawn ... defaults write` の引数になるため、`-array` のようにオプションとして
# 解釈される値を通さないよう先頭を英数字に限る。上限 32 文字は BCP 47 の言語タグ（zh-Hans-CN 等）と
# ロケール ID（zh_Hans_CN 等）に十分な長さ。拒否した値は public な run ログに出さない
# （session.yml の launch_args の検証と同じ方針）
validate_value() {
  local name=$1 value=$2
  [[ "$value" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] && [ "${#value}" -le 32 ] || {
    echo "${name} が不正（先頭は英数字、使えるのは [A-Za-z0-9_-] のみ・32 文字まで）" >&2
    exit 1
  }
}

# DEVICE_LANGUAGE と DEVICE_LOCALE を検証する。両方空か、両方指定で値が形式に合えば 0、それ以外は exit 1
validate() {
  if [ -z "${DEVICE_LANGUAGE:-}" ] && [ -z "${DEVICE_LOCALE:-}" ]; then
    return 0
  fi
  if [ -z "${DEVICE_LANGUAGE:-}" ] || [ -z "${DEVICE_LOCALE:-}" ]; then
    echo "device_language と device_locale は両方指定するか、両方空にする" >&2
    exit 1
  fi
  validate_value device_language "$DEVICE_LANGUAGE"
  validate_value device_locale "$DEVICE_LOCALE"
}

MODE="${1:?usage: set-simulator-language.sh validate | apply <udid>...}"
shift
case "$MODE" in
  validate)
    validate
    ;;
  apply)
    validate
    if [ -z "${DEVICE_LANGUAGE:-}" ]; then
      echo "device_language の指定なし。端末の言語は変えない"
      exit 0
    fi
    [ "$#" -ge 1 ] || { echo "apply には Simulator の UDID が要る" >&2; exit 1; }
    for udid in "$@"; do
      xcrun simctl spawn "$udid" defaults write -g AppleLanguages -array "$DEVICE_LANGUAGE"
      xcrun simctl spawn "$udid" defaults write -g AppleLocale -string "$DEVICE_LOCALE"
      # 起動中のプロセス (SpringBoard 等) は設定を読み直さないため、起動し直して反映する
      xcrun simctl shutdown "$udid"
      xcrun simctl bootstatus "$udid" -b
      echo "language set: ${DEVICE_LANGUAGE} / ${DEVICE_LOCALE} -> ${udid}"
    done
    ;;
  *)
    echo "不明なモード: ${MODE}（validate / apply）" >&2
    exit 1
    ;;
esac
