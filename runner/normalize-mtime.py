#!/usr/bin/env python3
"""git で追跡しているファイルの更新時刻を、ファイルの内容 (git の blob の hash) から決めた時刻に揃える。

actions/checkout は全ファイルの更新時刻を checkout した時刻にする。Xcode のビルドは入力ファイルの更新時刻が
変わると、内容が同じでもそのファイルを使う処理をやり直すため、復元した DerivedData が使われない
（実測: bannzai/Signalarm の同じ commit の 2 回目のビルドは、更新時刻を揃えて DerivedData を復元すると
342 秒が 73 秒になった。https://github.com/bannzai/Signalarm/actions/runs/47815013587 の dd の job）。
内容が同じファイルは runner と run が違っても同じ時刻になり、内容が変わったファイルだけ時刻が変わる。

何度実行しても同じ結果になる。引数: リポジトリのルート（省略時はカレントディレクトリ）。
"""
import os
import subprocess
import sys

# 時刻を過去の一定の範囲 (2001-09〜2010-03) に収めるための基準。未来の時刻はビルドのツールが警告するため使わない
BASE_EPOCH = 1_000_000_000
# git の submodule の行。作業ツリーではディレクトリで、時刻を揃える対象のファイルではない
GITLINK_MODE = "160000"


def main() -> int:
    """引数のリポジトリ（省略時はカレントディレクトリ）で、git が追跡するファイルの更新時刻とアクセス時刻を書き換える。

    揃えたファイルの数を標準出力に 1 行出して 0 を返す。作業ツリーに無いファイルと submodule は飛ばす。
    git ls-files が失敗した時は例外で終わる。
    """
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    count = 0
    for entry in subprocess.run(
        ["git", "-C", root, "ls-files", "-s", "-z"],
        check=True,
        capture_output=True,
    ).stdout.split(b"\0"):
        if not entry:
            continue
        meta, _, raw_path = entry.partition(b"\t")
        mode, blob_hash, _stage = meta.decode().split(" ")
        if mode == GITLINK_MODE:
            continue
        timestamp = BASE_EPOCH + int(blob_hash[:7], 16)
        try:
            os.utime(os.path.join(os.fsencode(root), raw_path), (timestamp, timestamp), follow_symlinks=False)
        except FileNotFoundError:
            # sparse checkout や、checkout の後に消されたファイル
            continue
        count += 1
    print(f"normalize-mtime: {count} files")
    return 0


if __name__ == "__main__":
    sys.exit(main())
