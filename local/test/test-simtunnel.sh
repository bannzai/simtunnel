#!/bin/bash
set -euo pipefail

repo_root=$(cd "$(dirname "$0")/../.." && pwd)
simtunnel="${repo_root}/local/simtunnel"
mkdir -p "${repo_root}/tmp"
test_dir=$(mktemp -d "${repo_root}/tmp/test-simtunnel.XXXXXX")
trap 'rm -rf "$test_dir"' EXIT

bin_dir="${test_dir}/bin"
gh_log="${test_dir}/gh.log"
curl_log="${test_dir}/curl.log"
session_ready="${test_dir}/session-ready"
curl_post_log="${test_dir}/curl-post.log"
open_log="${test_dir}/open.log"
# このファイルがある間は agentd の record/download がこのファイルの HTTP ステータスとエラーの JSON を返す
download_status_file="${test_dir}/download-status"
# このファイルがある間は agentd の record/download が 200 の本文の途中で切れる
download_cut_flag="${test_dir}/download-cut"
# gh run list が返す run（runID / status / headBranch / headSha の TSV。--status in_progress の時は runID だけを返す）
runs_file="${test_dir}/runs.tsv"
# tailscale status --json の出力
peers_file="${test_dir}/peers.json"
# 各ノードの agentd が /status で返す run_id（"<IPv4> <run_id>" の行。行の無い IP の agentd は応答しない。
# run_id が "-" の行は、run_id を返す前の版の agentd の応答にする）
agentd_run_ids_file="${test_dir}/agentd-run-ids"
# このファイルがある間は gh run list / tailscale status が失敗する
gh_failure_flag="${test_dir}/gh-fails"
tailscale_failure_flag="${test_dir}/tailscale-fails"
real_git=$(command -v git)
real_curl=$(command -v curl)
mkdir -p "$bin_dir"
: >"$gh_log"

cat >"${bin_dir}/gh" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >>"$GH_LOG"
if [ "${1:-}" = "workflow" ] && [ "${2:-}" = "run" ]; then
  : >"$SESSION_READY"
fi
if [ "${1:-}" = "run" ] && [ "${2:-}" = "list" ] && [ -f "$GH_FAILURE_FLAG" ]; then
  echo "HTTP 403: API rate limit exceeded" >&2
  exit 1
fi
if [ "${1:-}" = "run" ] && [ "${2:-}" = "list" ] && [ -f "$SESSION_READY" ]; then
  case " $* " in
    *" --status in_progress "*) cut -f1 "$RUNS_FILE" ;;
    *) cat "$RUNS_FILE" ;;
  esac
fi
EOF

cat >"${bin_dir}/git" <<'EOF'
#!/bin/bash
set -euo pipefail
if [ "${1:-}" = "ls-remote" ]; then
  printf '0123456789abcdef0123456789abcdef01234567\trefs/heads/feature\n'
  exit 0
fi
# mcp-config が .mcp.json の ignore 状態を調べる呼び出しは実物の git で答える
if [ "${1:-}" = "-C" ]; then
  exec "$REAL_GIT" "$@"
fi
exit 1
EOF

cat >"${bin_dir}/tailscale" <<'EOF'
#!/bin/bash
set -euo pipefail
if [ -f "$TAILSCALE_FAILURE_FLAG" ]; then
  echo "failed to connect to local tailscaled" >&2
  exit 1
fi
if [ ! -f "$SESSION_READY" ]; then
  [ "${2:-}" = "--json" ] && printf '{"Peer":{}}\n'
  exit 0
fi
if [ "${2:-}" = "--json" ]; then
  cat "$PEERS_FILE"
else
  # 実物の tailscale status と同じく、offline のノードの 5 列目は "offline," になる
  jq -r '.Peer[]? | [([.TailscaleIPs[] | select(test("^[0-9.]+$"))][0]), (.DNSName | split(".")[0]), "tagged-devices", "macOS", (if .Online then "active" else "offline, last seen 29m ago" end)] | join("  ")' "$PEERS_FILE"
fi
EOF

cat >"${bin_dir}/curl" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >>"$CURL_LOG"
url="${!#}"
case "$url" in
  http://*:8200/status)
    ip=${url#http://}
    ip=${ip%%:*}
    run_id=$(awk -v ip="$ip" '$1 == ip {print $2; exit}' "$AGENTD_RUN_IDS_FILE")
    [ -n "$run_id" ] || exit 7
    if [ "$run_id" = "-" ]; then
      printf '{"ok": true, "slots": 1, "verbs": []}\n'
      exit 0
    fi
    printf '{"ok": true, "run_id": "%s"}\n' "$run_id"
    exit 0
    ;;
esac
case "$*" in
  *:8200/token*) printf '{"token": "test-token"}' ;;
  *:8200/v1/record/download*)
    if [ -n "${STALL_SERVER_PORT:-}" ]; then
      # 本物の curl を、本文の途中で送信を止めるローカルの HTTP サーバへ向ける（打ち切りの引数を本物で確かめる）
      args=()
      for arg in "$@"; do
        args+=("${arg//100.64.0.1:8200/127.0.0.1:${STALL_SERVER_PORT}}")
      done
      exec "$REAL_CURL" "${args[@]}"
    fi
    { printf '%s\n' "$*"; cat; } >"$CURL_POST_LOG"
    out=""
    while [ $# -gt 0 ]; do
      [ "$1" = "-o" ] && out=$2
      shift
    done
    if [ -f "$DOWNLOAD_CUT_FLAG" ]; then
      # 200 を受けて本文の途中で切れた転送（curl の 18: partial file）
      printf 'partial video bytes' >"$out"
      printf '200'
      exit 18
    elif [ -f "$DOWNLOAD_STATUS_FILE" ]; then
      printf '{"ok": false, "error": "not found"}' >"$out"
      cat "$DOWNLOAD_STATUS_FILE"
    else
      printf 'fake mp4' >"$out"
      printf '200'
    fi
    ;;
  *:8200/v1/*)
    # -H @- で渡されたトークンのヘッダーも記録する
    { printf '%s\n' "$*"; cat; } >"$CURL_POST_LOG"
    printf '{"ok": true}'
    ;;
  *) printf '200' ;;
esac
EOF

# preview がブラウザで開く URL を記録する
cat >"${bin_dir}/open" <<'EOF'
#!/bin/bash
printf '%s' "$1" >"$OPEN_LOG"
EOF

chmod +x "${bin_dir}/gh" "${bin_dir}/git" "${bin_dir}/tailscale" "${bin_dir}/curl" "${bin_dir}/open"

run_simtunnel() {
  PATH="${bin_dir}:$PATH" \
    REAL_GIT="$real_git" \
    GH_LOG="$gh_log" \
    GH_FAILURE_FLAG="$gh_failure_flag" \
    TAILSCALE_FAILURE_FLAG="$tailscale_failure_flag" \
    CURL_LOG="$curl_log" \
    SESSION_READY="$session_ready" \
    RUNS_FILE="$runs_file" \
    PEERS_FILE="$peers_file" \
    AGENTD_RUN_IDS_FILE="$agentd_run_ids_file" \
    CURL_POST_LOG="$curl_post_log" \
    OPEN_LOG="$open_log" \
    DOWNLOAD_STATUS_FILE="$download_status_file" \
    DOWNLOAD_CUT_FLAG="$download_cut_flag" \
    REAL_CURL="$real_curl" \
    SIMTUNNEL_REPO="example/repo" \
    "$simtunnel" "$@"
}

# 対象 repo の in_progress の run は 111 の 1 件
write_runs() {
  printf '111\tin_progress\tfeature\t0123456789abcdef0123456789abcdef01234567\n' >"$runs_file"
}

# tailscale status --json の peer を 1 件書く。引数: HostName / MagicDNS 名の先頭ラベル / IPv4 / Online / Tags(JSON)
write_peer() {
  cat >>"$peers_file" <<EOF
{"HostName": "$1", "DNSName": "$2.example-tailnet.ts.net.", "TailscaleIPs": ["fd7a:115c:a1e0::1", "$3"], "Online": $4, "Tags": $5}
EOF
}

# write_peer で書いた peer 群を tailscale status --json の形にまとめる
finish_peers() {
  jq -s '{Peer: (to_entries | map({key: "nodekey:\(.key)", value: .value}) | from_entries)}' "$peers_file" >"${peers_file}.tmp"
  mv "${peers_file}.tmp" "$peers_file"
}

# run 111 が起動した tag:ci の runner だけがいる状態
write_runner_peer() {
  : >"$peers_file"
  write_peer simtunnel-sample simtunnel-sample 100.64.0.1 true '["tag:ci"]'
  finish_peers
  printf '100.64.0.1 111\n' >"$agentd_run_ids_file"
}

write_runs
: >"$agentd_run_ids_file"

assert_help_without_dispatch() {
  local expected_status=$1
  shift
  local output status
  : >"$gh_log"
  if output=$(run_simtunnel "$@" 2>&1); then
    status=0
  else
    status=$?
  fi
  if [ "$status" -ne "$expected_status" ]; then
    echo "終了コードが想定外: expected=${expected_status} actual=${status} args=$*" >&2
    return 1
  fi
  grep -q '^使い方:$' <<<"$output" || {
    echo "使い方が表示されなかった: args=$*" >&2
    return 1
  }
  if [ -s "$gh_log" ]; then
    echo "GitHub CLI が呼ばれた: args=$*" >&2
    cat "$gh_log" >&2
    return 1
  fi
}

assert_help_without_dispatch 0
assert_help_without_dispatch 0 --help
assert_help_without_dispatch 0 -h
assert_help_without_dispatch 0 --help up
assert_help_without_dispatch 0 up --help
assert_help_without_dispatch 0 up -h
assert_help_without_dispatch 1 up

assert_invalid_session_without_dispatch() {
  local session=$1
  local output
  : >"$gh_log"
  if output=$(run_simtunnel up "$session" 2>&1); then
    echo "不正な session 名が受理された: ${session}" >&2
    return 1
  fi
  grep -q 'session 名は小文字英数字で始まり、小文字英数字とハイフンのみ使用できる' <<<"$output"
  if [ -s "$gh_log" ]; then
    echo "不正な session 名で GitHub CLI が呼ばれた: ${session}" >&2
    cat "$gh_log" >&2
    return 1
  fi
}

assert_invalid_session_without_dispatch -mistaken-flag
assert_invalid_session_without_dispatch ""
assert_invalid_session_without_dispatch bad/name

rm -f "$session_ready"
: >"$gh_log"
write_runner_peer
output=$(run_simtunnel up sample --ref feature --device "iPhone 17 Pro" --duration 30 --wait 2>&1)
grep -q 'workflow run simulator-session.yml -R example/repo --ref feature -f session=sample -f device=iPhone 17 Pro -f duration_minutes=30' "$gh_log"
grep -q 'ready: http://100.64.0.1:8100' <<<"$output"

# agentd の POST に Content-Type と GET /token で取得したトークンが付く
run_simtunnel agentd sample relaunch '{"args": ["-UITEST"]}' >/dev/null
grep -q -- '-X POST http://100.64.0.1:8200/v1/relaunch -H Content-Type: application/json -H @- -d {"args": \["-UITEST"\]}' "$curl_post_log"
grep -qx 'X-Simtunnel-Token: test-token' "$curl_post_log"
if run_simtunnel agentd sample '../status' >/dev/null 2>&1; then
  echo "不正な動詞が受理された" >&2
  exit 1
fi

# 出力パス ($1) の隣に record-download の一時ファイル (<出力パス>.partial.*) が残っていたら失敗する
no_partial_files() {
  local leftover
  for leftover in "$1".partial*; do
    if [ -e "$leftover" ]; then
      echo "一時ファイルが残った: ${leftover}" >&2
      exit 1
    fi
  done
}

# record-download は録画の ID をトークン付きの POST で送り、受けた mp4 を出力パスに保存する
recording_id=0123456789abcdef0123456789abcdef
output=$(run_simtunnel record-download sample "$recording_id" "${test_dir}/out/video.mp4")
grep -q -- "-X POST http://100.64.0.1:8200/v1/record/download -H Content-Type: application/json -H @- -d {\"recordingId\": \"${recording_id}\"}" "$curl_post_log"
grep -qx 'X-Simtunnel-Token: test-token' "$curl_post_log"
[ "$(cat "${test_dir}/out/video.mp4")" = "fake mp4" ]
no_partial_files "${test_dir}/out/video.mp4"
grep -q "saved: ${test_dir}/out/video.mp4 (8 bytes)" <<<"$output"
# agentd がエラーを返した時は失敗し、出力パスにも途中のファイルにも何も残さない
printf '404' >"$download_status_file"
if output=$(run_simtunnel record-download sample "$recording_id" "${test_dir}/out/missing.mp4" 2>&1); then
  echo "agentd のエラーで record-download が成功した" >&2
  exit 1
fi
rm -f "$download_status_file"
grep -q 'HTTP 404' <<<"$output"
grep -q 'not found' <<<"$output"
[ ! -e "${test_dir}/out/missing.mp4" ]
no_partial_files "${test_dir}/out/missing.mp4"
# 200 を受けても転送が途中で切れた時（打ち切り・切断）は失敗し、途中までのファイルを残さない
: >"$download_cut_flag"
if output=$(run_simtunnel record-download sample "$recording_id" "${test_dir}/out/cut.mp4" 2>&1); then
  echo "途中で切れた転送で record-download が成功した" >&2
  exit 1
fi
rm -f "$download_cut_flag"
grep -q 'curl 終了コード 18 / HTTP 200' <<<"$output"
# 200 の本文は動画なので、途中まで受けた分を端末に出さない
if grep -q 'partial video bytes' <<<"$output"; then
  echo "途中で切れた動画の bytes が端末に出た" >&2
  exit 1
fi
[ ! -e "${test_dir}/out/cut.mp4" ]
no_partial_files "${test_dir}/out/cut.mp4"
# 200 以外で本文が空の時も失敗し、HTTP ステータスを出す
printf '502' >"$download_status_file"
if output=$(run_simtunnel record-download sample "$recording_id" "${test_dir}/out/empty.mp4" 2>&1); then
  echo "agentd の 502 で record-download が成功した" >&2
  exit 1
fi
rm -f "$download_status_file"
grep -q 'HTTP 502' <<<"$output"
[ ! -e "${test_dir}/out/empty.mp4" ]
no_partial_files "${test_dir}/out/empty.mp4"
# 出力パスがディレクトリの時は agentd に送らずに失敗する（mv がディレクトリの中へ移すため）
: >"$curl_post_log"
if run_simtunnel record-download sample "$recording_id" "${test_dir}/out" >/dev/null 2>&1; then
  echo "ディレクトリの出力パスで record-download が成功した" >&2
  exit 1
fi
[ ! -s "$curl_post_log" ]
# 出力パスを省略すると ./tmp/simtunnel-<session>-record-<recordingId>.mp4 に保存する
(
  cd "$test_dir"
  output=$(run_simtunnel record-download sample "$recording_id")
  grep -q "saved: ./tmp/simtunnel-sample-record-${recording_id}.mp4 (8 bytes)" <<<"$output"
  [ "$(cat "./tmp/simtunnel-sample-record-${recording_id}.mp4")" = "fake mp4" ]
)
# 本文の途中で送信が止まった転送は、本物の curl が --speed-time の 60 秒で打ち切り、何も残さない（約 60 秒かかる）
stall_port_file="${test_dir}/stall-port"
python3 -I -c '
import http.server, sys, time

class StallingHandler(http.server.BaseHTTPRequestHandler):
    """200 と Content-Length を返し、本文を少しだけ送って止まる agentd の代わり"""

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.send_response(200)
        self.send_header("Content-Type", "video/mp4")
        self.send_header("Content-Length", str(1024 * 1024))
        self.end_headers()
        self.wfile.write(b"stalled video bytes")
        self.wfile.flush()
        time.sleep(120)

    def log_message(self, *args):
        pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), StallingHandler)
open(sys.argv[1], "w").write(str(server.server_address[1]))
server.serve_forever()
' "$stall_port_file" &
stall_server_pid=$!
for _ in $(seq 50); do
  [ -s "$stall_port_file" ] && break
  sleep 0.1
done
started_at=$(date +%s)
if output=$(STALL_SERVER_PORT=$(cat "$stall_port_file") run_simtunnel record-download sample "$recording_id" "${test_dir}/out/stalled.mp4" 2>&1); then
  echo "止まった転送で record-download が成功した" >&2
  exit 1
fi
elapsed=$(($(date +%s) - started_at))
grep -q 'curl 終了コード 28 ' <<<"$output"
# --speed-time の 60 秒で打ち切り、全体の上限時間（旧 120 秒）を待たない
[ "$elapsed" -ge 55 ] && [ "$elapsed" -lt 100 ] || { echo "打ち切りまでの秒数が想定外: ${elapsed}" >&2; exit 1; }
[ ! -e "${test_dir}/out/stalled.mp4" ]
no_partial_files "${test_dir}/out/stalled.mp4"
# 転送の途中で中断された時 (TERM。端末の Ctrl-C は curl と同時に INT を受ける) も一時ファイルを残さない
# (バックグラウンドのジョブは INT を無視した状態で始まるため、テストでは TERM で中断する)
STALL_SERVER_PORT=$(cat "$stall_port_file") run_simtunnel record-download sample "$recording_id" "${test_dir}/out/interrupted.mp4" >/dev/null 2>&1 &
for _ in $(seq 100); do
  compgen -G "${test_dir}/out/interrupted.mp4.partial.*" >/dev/null && [ -s "$(compgen -G "${test_dir}/out/interrupted.mp4.partial.*" | head -1)" ] && break
  sleep 0.1
done
pkill -TERM -f "${test_dir}/out/interrupted.mp4"
# 間のコマンドはどれもフォアグラウンドのため、$! は record-download のジョブのまま
if wait $!; then
  echo "中断された record-download が成功した" >&2
  exit 1
fi
kill "$stall_server_pid" 2>/dev/null || true
[ ! -e "${test_dir}/out/interrupted.mp4" ]
no_partial_files "${test_dir}/out/interrupted.mp4"
# record/start が返す形（32 桁の小文字 16 進数）でない ID は agentd に送らない
: >"$curl_post_log"
for bad_id in "${recording_id}0" "0123456789ABCDEF0123456789ABCDEF" '../agentd-audit' ''; do
  if run_simtunnel record-download sample "$bad_id" >/dev/null 2>&1; then
    echo "不正な recordingId が受理された: ${bad_id}" >&2
    exit 1
  fi
done
[ ! -s "$curl_post_log" ]
# 動画を端末に出さないよう、agentd サブコマンドからの record/download は受けない
if run_simtunnel agentd sample record/download "{\"recordingId\": \"${recording_id}\"}" >/dev/null 2>&1; then
  echo "agentd サブコマンドで record/download が受理された" >&2
  exit 1
fi

echo "PASS: local/simtunnel の引数解析"

# status が WDA の /status に接続した IP を返す（接続しなかった時は空）
status_target_ip() {
  : >"$curl_log"
  run_simtunnel status sample >/dev/null 2>&1 || true
  sed -n 's|.*http://\([0-9.]*\):8100/status.*|\1|p' "$curl_log"
}

assert_status_target() {
  local expected=$1 description=$2 actual
  actual=$(status_target_ip)
  if [ "$actual" != "$expected" ]; then
    echo "${description}: 接続先が想定外 expected='${expected}' actual='${actual}'" >&2
    return 1
  fi
}

: >"$session_ready"

write_runner_peer
assert_status_target 100.64.0.1 "tag:ci を持ち、agentd が対象の run id を返すノード"

: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 true 'null'
finish_peers
printf '100.64.0.9 111\n' >"$agentd_run_ids_file"
assert_status_target "" "tag:ci の無いノード（agentd が対象の run id を返しても採用しない）"

: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 true '["tag:other"]'
finish_peers
assert_status_target "" "tag:ci 以外のタグだけを持つノード"

: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 false '["tag:ci"]'
finish_peers
assert_status_target "" "offline のノード"

: >"$peers_file"
write_peer simtunnel-other simtunnel-other 100.64.0.9 true '["tag:ci"]'
finish_peers
assert_status_target "" "HostName が一致しないノード"

: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 true '["tag:ci"]'
finish_peers
printf '100.64.0.9 222\n' >"$agentd_run_ids_file"
assert_status_target "" "agentd が別の run id を返すノード（別 repo の同名セッション）"

: >"$agentd_run_ids_file"
assert_status_target "" "agentd が応答しないノード"

# 別 repo の同名セッションが先に参加し、対象の runner の MagicDNS 名に接尾辞が付いても、対象の runner を採用する
: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 true '["tag:ci"]'
write_peer simtunnel-sample simtunnel-sample-1 100.64.0.1 true '["tag:ci"]'
finish_peers
printf '100.64.0.9 222\n100.64.0.1 111\n' >"$agentd_run_ids_file"
assert_status_target 100.64.0.1 "別 repo の同名セッションと runner の併存"

# 同名を名乗った tag:ci の無いノードと正規の runner が並んでも、runner だけを採用する
: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 true 'null'
write_peer simtunnel-sample simtunnel-sample-1 100.64.0.1 true '["tag:ci"]'
finish_peers
printf '100.64.0.9 111\n100.64.0.1 111\n' >"$agentd_run_ids_file"
assert_status_target 100.64.0.1 "tag:ci の無い偽ノードと runner の併存"

write_runner_peer
: >"$runs_file"
assert_status_target "" "対象 repo に実行中の run が無い"
write_runs

echo "PASS: session_ip の接続先検証"

# status が失敗し、標準エラーに expected の文言を出し、標準出力に何も出さないことを確かめる
assert_status_diagnosis() {
  local expected=$1 description=$2 stdout_file stderr_file
  stdout_file="${test_dir}/status.stdout"
  stderr_file="${test_dir}/status.stderr"
  if run_simtunnel status sample >"$stdout_file" 2>"$stderr_file"; then
    echo "${description}: status が成功した" >&2
    return 1
  fi
  grep -qF -- "$expected" "$stderr_file" || {
    echo "${description}: 診断に「${expected}」が無い" >&2
    cat "$stderr_file" >&2
    return 1
  }
  [ ! -s "$stdout_file" ] || {
    echo "${description}: 標準出力に診断が混ざった" >&2
    cat "$stdout_file" >&2
    return 1
  }
}

: >"$runs_file"
write_runner_peer
assert_status_diagnosis "in_progress の run が無い" "in_progress の run が無い"
write_runs

: >"$gh_failure_flag"
assert_status_diagnosis "gh run list が失敗" "gh の失敗"
assert_status_diagnosis "HTTP 403" "gh の失敗の内容"
rm -f "$gh_failure_flag"

: >"$tailscale_failure_flag"
assert_status_diagnosis "tailscale status が失敗" "tailscale の失敗"
rm -f "$tailscale_failure_flag"

: >"$peers_file"
write_peer simtunnel-other simtunnel-other 100.64.0.9 true '["tag:ci"]'
finish_peers
assert_status_diagnosis "HostName が simtunnel-sample のノードが無い" "HostName が一致するノードが無い"

: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 true '["tag:other"]'
finish_peers
printf '100.64.0.9 111\n' >"$agentd_run_ids_file"
assert_status_diagnosis "tag:ci が無い" "tag"

: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 false '["tag:ci"]'
finish_peers
assert_status_diagnosis "offline" "online"

: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 true '["tag:ci"]'
finish_peers
: >"$agentd_run_ids_file"
assert_status_diagnosis "agentd (:8200/status) が応答しない" "agentd の無応答"

# run_id を返す前の版の agentd は、固定 SHA が古い caller が起動したノード
printf '100.64.0.9 -\n' >"$agentd_run_ids_file"
assert_status_diagnosis "run_id を返さない" "run_id が無い"
assert_status_diagnosis "固定する simtunnel の SHA が df6b849 より前" "固定 SHA が古いことの案内"
assert_status_diagnosis "git ls-remote https://github.com/bannzai/simtunnel.git main" "固定 SHA の更新先の案内"
# status はここで失敗するため、pipefail で条件が偽にならないよう出力を受けてから否定のアサーションを当てる
output=$(run_simtunnel status sample 2>&1 || true)
if grep -qF 'HostName が simtunnel-sample のノードが無い' <<<"$output"; then
  echo "ノードがあるのに「ノードが無い」と返した" >&2
  exit 1
fi

# grep のオプションに見える run_id（-e<in_progress の run id>）は照合を通さない
printf '100.64.0.9 -e111\n' >"$agentd_run_ids_file"
assert_status_diagnosis "in_progress の run と一致しない" "オプションに見える run_id"
# 同じ run id を数字だけで返すノードは照合を通す
printf '100.64.0.9 111\n' >"$agentd_run_ids_file"
run_simtunnel status sample >/dev/null 2>&1 || {
  echo "in_progress の run id を返すノードを照合で通さなかった" >&2
  exit 1
}

printf '100.64.0.9 222\n' >"$agentd_run_ids_file"
assert_status_diagnosis "in_progress の run と一致しない" "run_id の不一致"
output=$(run_simtunnel status sample 2>&1 || true)
if grep -qF '固定する simtunnel の SHA' <<<"$output"; then
  echo "run_id を返すノードに固定 SHA の案内を出した" >&2
  exit 1
fi

# 接続先が見つかった時は、同名の別ノードの診断を出さない
: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 true '["tag:ci"]'
write_peer simtunnel-sample simtunnel-sample-1 100.64.0.1 true '["tag:ci"]'
finish_peers
printf '100.64.0.9 222\n100.64.0.1 111\n' >"$agentd_run_ids_file"
output=$(run_simtunnel status sample 2>&1) || {
  echo "接続先が見つかるのに status が失敗した" >&2
  exit 1
}
if grep -qF '診断:' <<<"$output"; then
  echo "接続先が見つかったのに診断を出した" >&2
  exit 1
fi

echo "PASS: session_ip は接続先を確認できない原因を標準エラーに出す"

# preview は検証したノード自身の MagicDNS 名で開く（先着の別ノードに解決される simtunnel-sample ではなく -1 の方）
: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 true '["tag:ci"]'
write_peer simtunnel-sample simtunnel-sample-1 100.64.0.1 true '["tag:ci"]'
finish_peers
printf '100.64.0.9 222\n100.64.0.1 111\n' >"$agentd_run_ids_file"
run_simtunnel preview sample >/dev/null
[ "$(cat "$open_log")" = "http://simtunnel-sample-1.example-tailnet.ts.net:3200" ] || {
  echo "preview が検証済みノードの MagicDNS 名を開いていない: $(cat "$open_log")" >&2
  exit 1
}

echo "PASS: preview の接続先"

mcp_dir="${test_dir}/mcp"
mkdir -p "$mcp_dir"
run_simtunnel mcp-config sample "$mcp_dir" --slot 1 >/dev/null
[ "$(jq -r '.mcpServers.simtunnel.env.SIMTUNNEL_WDA_URL' "${mcp_dir}/.mcp.json")" = "http://100.64.0.1:8101" ] || {
  echo ".mcp.json の URL が検証済みノードの IP を指していない" >&2
  cat "${mcp_dir}/.mcp.json" >&2
  exit 1
}

: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 true 'null'
finish_peers
if run_simtunnel mcp-config sample "$mcp_dir" >/dev/null 2>&1; then
  echo "検証できないノードしか無いのに mcp-config が成功した" >&2
  exit 1
fi
[ "$(jq -r '.mcpServers.simtunnel.env.SIMTUNNEL_WDA_URL' "${mcp_dir}/.mcp.json")" = "http://100.64.0.1:8101" ] || {
  echo "検証に失敗した mcp-config が .mcp.json を書き換えた" >&2
  exit 1
}

echo "PASS: mcp-config の接続先"

write_runner_peer
unignored_repo="${test_dir}/unignored-repo"
mkdir -p "$unignored_repo"
# test_dir は simtunnel リポジトリの ignore 済みの tmp/ 配下のため、独立した git リポジトリを作る
"$real_git" init -q "$unignored_repo"
if run_simtunnel mcp-config sample "$unignored_repo" >/dev/null 2>&1; then
  echo ".mcp.json が ignore されていないリポジトリで mcp-config が成功した" >&2
  exit 1
fi
[ ! -e "${unignored_repo}/.mcp.json" ] || { echo "ignore されていない .mcp.json に実 IP を書いた" >&2; exit 1; }

printf '.mcp.json\n' >>"${unignored_repo}/.git/info/exclude"
run_simtunnel mcp-config sample "$unignored_repo" >/dev/null
[ -f "${unignored_repo}/.mcp.json" ] || { echo "ignore 済みの .mcp.json を書かなかった" >&2; exit 1; }

echo "PASS: mcp-config は ignore されていない .mcp.json に書かない"

# 待機の sleep の間に旧ノードの登録が tailnet から消えた状態を作る
cat >"${bin_dir}/sleep" <<'EOF'
#!/bin/bash
printf '{"Peer":{}}\n' >"$PEERS_FILE"
EOF
chmod +x "${bin_dir}/sleep"

# 期限切れのセッションの offline のノードだけが残り、対象 repo に run が無い状態
write_offline_peer() {
  : >"$peers_file"
  write_peer simtunnel-sample simtunnel-sample 100.64.0.1 false '["tag:ci"]'
  finish_peers
}

: >"$runs_file"
write_offline_peer
: >"$gh_log"
output=$(run_simtunnel up sample 2>&1) || {
  echo "offline のノードだけが残る同名セッションの up が失敗した" >&2
  printf '%s\n' "$output" >&2
  exit 1
}
if grep -q 'tailnet に存在するが' <<<"$output"; then
  echo "offline のノードを online と判定し、repo の取り違えを案内した" >&2
  exit 1
fi
grep -q '登録が tailnet から消えるのを待機中' <<<"$output"
grep -q '^workflow run simulator-session.yml -R example/repo -f session=sample ' "$gh_log"

write_offline_peer
if run_simtunnel down sample >/dev/null 2>&1; then :; else
  echo "offline のノードだけが残る down が冪等に成功しなかった" >&2
  exit 1
fi

write_runner_peer
: >"$gh_log"
if output=$(run_simtunnel up sample 2>&1); then
  echo "online のノードがあり run が無いのに up が成功した" >&2
  exit 1
fi
grep -q 'tailnet に存在するが、example/repo に対象 run が見つからない' <<<"$output"
if grep -q '^workflow run' "$gh_log"; then
  echo "repo の取り違えの疑いがあるのに dispatch した" >&2
  exit 1
fi
write_runs

echo "PASS: session_node_online は offline のノードを online としない"

# 待機の sleep の回数を数える（1 回 15 秒）
sleep_log="${test_dir}/sleep.log"
cat >"${bin_dir}/sleep" <<EOF
#!/bin/bash
printf '%s\n' "\$1" >>"${sleep_log}"
EOF
chmod +x "${bin_dir}/sleep"

# 準備完了しないセッションは SIMTUNNEL_WAIT_MINUTES 分（15 秒 × 分 × 4 回）で待機を打ち切る
printf '{"Peer":{}}\n' >"$peers_file"
: >"$sleep_log"
if output=$(SIMTUNNEL_WAIT_MINUTES=2 run_simtunnel wait sample 2>&1); then
  echo "準備完了しないセッションの wait が成功した" >&2
  exit 1
fi
[ "$(wc -l <"$sleep_log" | tr -d ' ')" = "8" ] || {
  echo "SIMTUNNEL_WAIT_MINUTES=2 の待機回数が 8 回でない: $(wc -l <"$sleep_log" | tr -d ' ')" >&2
  exit 1
}
grep -q '2 分以内に準備完了しなかった' <<<"$output"

# 既定の上限は 20 分（80 回）。テストを実行する環境の値を継がないよう外す
: >"$sleep_log"
(unset SIMTUNNEL_WAIT_MINUTES; run_simtunnel wait sample >/dev/null 2>&1) || true
[ "$(wc -l <"$sleep_log" | tr -d ' ')" = "80" ] || {
  echo "既定の待機回数が 80 回でない: $(wc -l <"$sleep_log" | tr -d ' ')" >&2
  exit 1
}

# 不正な値は dispatch の前に止める
assert_invalid_wait_minutes_without_dispatch() {
  local value=$1
  local output
  : >"$gh_log"
  : >"$runs_file"
  if output=$(SIMTUNNEL_WAIT_MINUTES="$value" run_simtunnel up sample --wait 2>&1); then
    echo "不正な SIMTUNNEL_WAIT_MINUTES が受理された: ${value}" >&2
    return 1
  fi
  grep -q 'SIMTUNNEL_WAIT_MINUTES は 1〜360 の整数' <<<"$output"
  if grep -q '^workflow run' "$gh_log"; then
    echo "不正な SIMTUNNEL_WAIT_MINUTES で dispatch した: ${value}" >&2
    return 1
  fi
}

assert_invalid_wait_minutes_without_dispatch 0
assert_invalid_wait_minutes_without_dispatch 010
assert_invalid_wait_minutes_without_dispatch abc
assert_invalid_wait_minutes_without_dispatch -5
# 4 倍すると bash の 64bit 整数が負に折り返し、1 回も待たずに失敗する値
assert_invalid_wait_minutes_without_dispatch 2305843009213693952
assert_invalid_wait_minutes_without_dispatch 361
write_runs

echo "PASS: SIMTUNNEL_WAIT_MINUTES で待機の上限を変えられる"

# wait は繰り返しの中で同じ診断を 1 回だけ出す（上限 1 分 = 4 回試す）
: >"$peers_file"
write_peer simtunnel-sample simtunnel-sample 100.64.0.9 true '["tag:ci"]'
finish_peers
printf '100.64.0.9 -\n' >"$agentd_run_ids_file"
if output=$(SIMTUNNEL_WAIT_MINUTES=1 run_simtunnel wait sample 2>&1); then
  echo "run_id を返さないノードしか無いのに wait が成功した" >&2
  exit 1
fi
[ "$(grep -c 'run_id を返さない' <<<"$output")" = "1" ] || {
  echo "同じ診断を繰り返し出した" >&2
  printf '%s\n' "$output" >&2
  exit 1
}

# 待機の途中で変わった診断は改めて出す。1 回目は run_id の無い応答、以降は agentd の無応答
cat >"${bin_dir}/sleep" <<EOF
#!/bin/bash
: >"${agentd_run_ids_file}"
EOF
printf '100.64.0.9 -\n' >"$agentd_run_ids_file"
if output=$(SIMTUNNEL_WAIT_MINUTES=1 run_simtunnel wait sample 2>&1); then
  echo "接続先を確認できないのに wait が成功した" >&2
  exit 1
fi
[ "$(grep -c 'run_id を返さない' <<<"$output")" = "1" ] && [ "$(grep -c 'agentd (:8200/status) が応答しない' <<<"$output")" = "1" ] || {
  echo "変わった診断が 1 回ずつ出ていない" >&2
  printf '%s\n' "$output" >&2
  exit 1
}

# 消えた診断が戻った時は改めて出す。試行ごとに run_id の無い応答 → agentd の無応答 → run_id の無い応答 → 同じ
sleep_count_file="${test_dir}/sleep-count"
printf '0\n' >"$sleep_count_file"
cat >"${bin_dir}/sleep" <<EOF
#!/bin/bash
count=\$((\$(cat "${sleep_count_file}") + 1))
printf '%s\n' "\$count" >"${sleep_count_file}"
if [ "\$count" = "1" ]; then
  : >"${agentd_run_ids_file}"
else
  printf '100.64.0.9 -\n' >"${agentd_run_ids_file}"
fi
EOF
printf '100.64.0.9 -\n' >"$agentd_run_ids_file"
if output=$(SIMTUNNEL_WAIT_MINUTES=1 run_simtunnel wait sample 2>&1); then
  echo "接続先を確認できないのに wait が成功した" >&2
  exit 1
fi
[ "$(grep -c 'run_id を返さない' <<<"$output")" = "2" ] && [ "$(grep -c 'agentd (:8200/status) が応答しない' <<<"$output")" = "1" ] || {
  echo "戻った診断を改めて出していない" >&2
  printf '%s\n' "$output" >&2
  exit 1
}

echo "PASS: wait は同じ診断を繰り返さない"
