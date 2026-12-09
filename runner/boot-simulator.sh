#!/bin/bash
# 指定名の iOS Simulator を COUNT 台起動し、UDID を GITHUB_ENV に書き出す
# (SIMULATOR_UDID = 1 台目 / SIMULATOR_UDIDS = 全台のスペース区切り)。
# 2 台目以降は基準デバイスの clone（"<name> simtunnel-<i>"）を使う。
# 起動済み・clone 済みならそのまま使う（冪等）。
# SKIP_BOOT=1 の時は UDID を決めて書き出すだけで起動しない（アプリのビルドを起動の前に行うため。
# 起動の直後は runner 全体が遅くなる。参照: PROJECT.md「アプリのビルドキャッシュ」）。
set -euo pipefail

DEVICE_NAME="${1:?usage: boot-simulator.sh <device-name> [count]}"
COUNT="${2:-1}"
[[ "$COUNT" =~ ^[0-9]+$ ]] && [ "$COUNT" -ge 1 ] || { echo "simulators は 1 以上の整数: $COUNT" >&2; exit 1; }

find_device() {
  # 同名デバイスが複数ランタイムに存在するため、ランタイムキーの降順 = 最新 OS を優先する
  xcrun simctl list devices available --json \
    | jq -r --arg name "$1" \
        '[.devices | to_entries | sort_by(.key) | reverse | .[] | select(.key | contains("iOS")) | .value[] | select(.name == $name)][0].udid // empty'
}

BASE_UDID=$(find_device "$DEVICE_NAME")
if [ -z "$BASE_UDID" ]; then
  echo "Simulator が見つからない: ${DEVICE_NAME}" >&2
  echo "利用可能なデバイス:" >&2
  xcrun simctl list devices available >&2
  exit 1
fi

UDIDS=("$BASE_UDID")
# BSD seq は `seq 2 1` が逆順（2 1）を返すため、COUNT=1 ではループ自体を実行しない
if [ "$COUNT" -ge 2 ]; then
  for i in $(seq 2 "$COUNT"); do
    CLONE_NAME="${DEVICE_NAME} simtunnel-${i}"
    CLONE_UDID=$(find_device "$CLONE_NAME")
    if [ -z "$CLONE_UDID" ]; then
      CLONE_UDID=$(xcrun simctl clone "$BASE_UDID" "$CLONE_NAME")
      echo "cloned: ${CLONE_NAME} (${CLONE_UDID})"
    fi
    UDIDS+=("$CLONE_UDID")
  done
fi

[ "${#UDIDS[@]}" -eq "$COUNT" ] || {
  echo "起動対象の台数が simulators=${COUNT} と一致しない: ${UDIDS[*]}" >&2
  exit 1
}

# UDID の Simulator の今の状態 (Booted / Shutdown / Shutting Down 等) を返す
device_state() {
  xcrun simctl list devices --json | jq -r --arg u "$1" '[.devices[][] | select(.udid == $u)][0].state // empty'
}

# 1 台を起動し、状態が Booted になったことを確かめる。起動の直後に Shutting Down へ移った時は、Shutdown か Booted に
# なるまで待って起動し直す。ビルドの直後に起動した run で、bootstatus が終わった 1 秒後に Shutting Down になり
# install が失敗した（実測: https://github.com/bannzai/doquiz/actions/runs/48347733558 。Shutting Down になる仕組みは未確認）
boot_device() {
  # 3 回: 上の実測では 1 回の起動し直しで足りる想定。続けて落ちる時は別の原因として失敗させる
  for attempt in 1 2 3; do
    echo "boot: $1 (attempt ${attempt})"
    # 未起動なら boot して完了まで待ち、起動済みなら即返る。失敗しても下で状態を見て判断する
    xcrun simctl bootstatus "$1" -b || true
    [ "$(device_state "$1")" = "Booted" ] && return 0
    echo "boot: $1 is '$(device_state "$1")' after bootstatus" >&2
    # Shutting Down の間は boot できないため、終わるまで待つ。120 秒: 起動 1 回分 (実測 18〜153 秒) と同程度の上限
    for _ in $(seq 1 60); do
      case "$(device_state "$1")" in Booted) return 0 ;; Shutdown) break ;; esac
      sleep 2 # 状態の確かめ (simctl list) は 1 秒未満で返るため、問い合わせを増やしすぎない間隔にした
    done
  done
  echo "Simulator を起動できなかった: $1" >&2
  return 1
}

if [ "${SKIP_BOOT:-}" != "1" ]; then
  for u in "${UDIDS[@]}"; do
    boot_device "$u"
  done
fi

{
  echo "SIMULATOR_UDID=${UDIDS[0]}"
  echo "SIMULATOR_UDIDS=${UDIDS[*]}"
} >> "${GITHUB_ENV:-/dev/null}"
if [ "${SKIP_BOOT:-}" = "1" ]; then
  echo "resolved (not booted): ${UDIDS[*]}"
else
  echo "booted: ${UDIDS[*]}"
fi
