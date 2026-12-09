#!/bin/bash
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TEST_ROOT="${REPO_ROOT}/tmp/test-normalize-mtime.$$"

# テストが作った一時ディレクトリを消す
cleanup() {
  rm -rf -- "$TEST_ROOT"
}
trap cleanup EXIT

# 引数のパスの更新時刻を秒で出す (symlink は指す先ではなく symlink 自身の時刻)
mtime() {
  python3 -c 'import os,sys; print(int(os.lstat(sys.argv[1]).st_mtime))' "$1"
}

# 引数の理由を標準エラーに出してテストを失敗で終える
fail() {
  echo "test-normalize-mtime: FAIL: $1" >&2
  exit 1
}

# 引数のリポジトリに normalize-mtime.py を実行する
normalize() {
  python3 "${REPO_ROOT}/runner/normalize-mtime.py" "$1" >/dev/null
}

# 引数のパスに、ファイル 2 つと symlink 1 つを commit した git リポジトリを作る
make_repo() {
  local dir=$1
  mkdir -p "$dir/Sources/sub dir"
  git -C "$dir" init -q
  printf 'let a = 1\n' >"$dir/Sources/A.swift"
  printf 'let b = 2\n' >"$dir/Sources/sub dir/B 日本語.swift"
  ln -s A.swift "$dir/Sources/Link.swift"
  git -C "$dir" add -A
  git -C "$dir" -c user.name=t -c user.email=t@example.com commit -q -m init
}

ONE="${TEST_ROOT}/one"
TWO="${TEST_ROOT}/two"
B_PATH="Sources/sub dir/B 日本語.swift"

# 別々の checkout (時刻が違う) でも、内容が同じファイルは同じ時刻になる
make_repo "$ONE"
make_repo "$TWO"
touch -t 202001010000 "$ONE/Sources/A.swift"
touch -t 202501010000 "$TWO/Sources/A.swift"
normalize "$ONE"
normalize "$TWO"
A_ONE=$(mtime "$ONE/Sources/A.swift")
[ "$A_ONE" = "$(mtime "$TWO/Sources/A.swift")" ] || fail "内容が同じファイルの時刻が checkout ごとに違う"
[ "$(mtime "$ONE/$B_PATH")" = "$(mtime "$TWO/$B_PATH")" ] || fail "空白と日本語を含むパスの時刻が揃わない"
[ "$A_ONE" != "$(mtime "$ONE/$B_PATH")" ] || fail "内容が違うファイルが同じ時刻になった"
[ "$A_ONE" -lt "$(date +%s)" ] || fail "未来の時刻になった"

# symlink は、指す先ではなく symlink 自身の時刻を揃える (指す先の時刻は指す先の内容で決まる)
[ "$(mtime "$ONE/Sources/Link.swift")" = "$(mtime "$TWO/Sources/Link.swift")" ] || fail "symlink の時刻が揃わない"
[ "$(mtime "$ONE/Sources/Link.swift")" != "$A_ONE" ] || fail "symlink が指す先と同じ時刻になった (指す先を書き換えている)"

# 何度実行しても同じ時刻になる
normalize "$ONE"
[ "$(mtime "$ONE/Sources/A.swift")" = "$A_ONE" ] || fail "2 回目の実行で時刻が変わった"

# 内容を変えて commit したファイルだけ時刻が変わる
B_BEFORE=$(mtime "$ONE/$B_PATH")
printf 'let a = 100\n' >"$ONE/Sources/A.swift"
git -C "$ONE" -c user.name=t -c user.email=t@example.com commit -q -am change
normalize "$ONE"
[ "$(mtime "$ONE/Sources/A.swift")" != "$A_ONE" ] || fail "内容を変えたファイルの時刻が変わらない"
[ "$(mtime "$ONE/$B_PATH")" = "$B_BEFORE" ] || fail "内容を変えていないファイルの時刻が変わった"

# 追跡しているのに作業ツリーに無いファイルがあっても止まらず、残りのファイルを揃える
touch -t 202501010000 "$TWO/$B_PATH"
rm "$TWO/Sources/A.swift"
normalize "$TWO" || fail "作業ツリーに無いファイルで止まった"
[ "$(mtime "$TWO/$B_PATH")" = "$B_BEFORE" ] || fail "作業ツリーに無いファイルの後のファイルを揃えていない"

# submodule (index では mode 160000 の行) のディレクトリの時刻は変えない (中のファイルは submodule 側の index が持つ)
mkdir "$TWO/Vendor"
touch -t 202501010000 "$TWO/Vendor"
VENDOR_BEFORE=$(mtime "$TWO/Vendor")
git -C "$TWO" update-index --add --cacheinfo "160000,$(git -C "$TWO" rev-parse HEAD),Vendor"
normalize "$TWO" || fail "submodule で止まった"
[ "$(mtime "$TWO/Vendor")" = "$VENDOR_BEFORE" ] || fail "submodule のディレクトリの時刻を変えた"

echo "test-normalize-mtime: PASS"
