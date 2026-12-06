#!/usr/bin/env python3
"""agentd の許可リスト（許可した動詞だけが通り、それ以外は 4xx で拒否される）を検証する。

simctl は PATH に置いたスタブ xcrun に差し替えるため、Simulator が無くても実行できる。
実行: python3 runner/test/test-agentd.py
"""
import ast
import http.client
import importlib.util
import json
import os
import re
import signal
import stat
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request

RUNNER_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

spec = importlib.util.spec_from_file_location("agentd", os.path.join(RUNNER_DIR, "agentd.py"))
agentd_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(agentd_module)

USER_BUNDLE_ID = "com.example.sample"
SLOT_UDIDS = ["UDID-0", "UDID-1"]
ORIGINAL_STOP_SIGNALS = agentd_module.RECORD_STOP_SIGNALS
ORIGINAL_READY_TIMEOUT_SECONDS = agentd_module.RECORD_READY_TIMEOUT_SECONDS
ORIGINAL_MAX_FINISHED_RECORDINGS = agentd_module.MAX_FINISHED_RECORDINGS

# 実 simctl の listapps と同じ OpenStep plist を返し、呼ばれた引数を argv ログへ残すスタブ
XCRUN_STUB = r"""#!/bin/bash
printf '%s\n' "$*" >> "$XCRUN_ARGV_LOG"
if [ "${4:-}" = "recordVideo" ]; then
  # 実際の recordVideo は SIGINT を受けるまで動き続け、出力ファイルを書く
  [ "${XCRUN_RECORD_FAIL:-0}" = "1" ] && exit 1
  # 実際の simctl は録画開始時に "Recording started" を出し、出力ファイルは終了時に書く
  [ "${XCRUN_RECORD_NEVER_READY:-0}" != "1" ] && echo "Recording started"
  printf 'fake video' > "${!#}"
  # 起動直後の停止で SIGINT を取りこぼす実機の挙動を再現する
  [ "${XCRUN_RECORD_IGNORE_SIGINT:-0}" = "1" ] && trap '' INT || trap 'exit 0' INT
  while true; do sleep 0.1; done
fi
if [ "$2" = "listapps" ]; then
  cat <<'PLIST'
{
    "com.example.sample" = {
        ApplicationType = User;
        CFBundleIdentifier = "com.example.sample";
    };
    "com.apple.Maps" = {
        ApplicationType = System;
        CFBundleIdentifier = "com.apple.Maps";
    };
    "com.facebook.WebDriverAgentRunner.xctrunner" = {
        ApplicationType = User;
        CFBundleIdentifier = "com.facebook.WebDriverAgentRunner.xctrunner";
    };
}
PLIST
fi
exit 0
"""


class AgentdTestCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        bin_dir = os.path.join(cls.tmp.name, "bin")
        os.makedirs(bin_dir)
        stub = os.path.join(bin_dir, "xcrun")
        with open(stub, "w", encoding="utf-8") as f:
            f.write(XCRUN_STUB)
        os.chmod(stub, os.stat(stub).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

        cls.argv_log = os.path.join(cls.tmp.name, "xcrun-argv.log")
        os.environ["XCRUN_ARGV_LOG"] = cls.argv_log
        os.environ["PATH"] = bin_dir + os.pathsep + os.environ["PATH"]

        cls.work_dir = os.path.join(cls.tmp.name, "work")
        cls.server = agentd_module.build_server(SLOT_UDIDS, cls.work_dir, 0)
        cls.base_url = f"http://127.0.0.1:{cls.server.server_address[1]}"
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        # 停止しないまま終わったテストの録画スタブが残らないよう回収する
        cls.server.agentd.stop_all_recordings()
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join(timeout=5)
        cls.tmp.cleanup()

    def setUp(self):
        open(self.argv_log, "w", encoding="utf-8").close()

    def auth_headers(self):
        """CLI と同じく、POST が通るのに必要なヘッダー（Content-Type とトークン）"""
        return {"Content-Type": "application/json", agentd_module.TOKEN_HEADER: self.server.agentd.token}

    def put_auth_headers(self, connection):
        """http.client で組み立てる要求に auth_headers を付ける"""
        for name, value in self.auth_headers().items():
            connection.putheader(name, value)

    def get_token(self, headers):
        """GET /token を送り、(HTTP ステータス, 応答 JSON) を返す"""
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_address[1], timeout=10)
        try:
            connection.request("GET", "/token", headers=headers)
            response = connection.getresponse()
            return response.status, json.loads(response.read().decode("utf-8"))
        finally:
            connection.close()

    def post(self, path, body, headers=None):
        request = urllib.request.Request(
            self.base_url + path,
            data=json.dumps(body).encode("utf-8"),
            headers=self.auth_headers() if headers is None else headers,
            method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                return response.status, json.loads(response.read().decode("utf-8"))
        except urllib.error.HTTPError as error:
            with error:
                return error.code, json.loads(error.read().decode("utf-8"))

    def simctl_calls(self):
        with open(self.argv_log, encoding="utf-8") as f:
            return [line.strip() for line in f if line.strip() and "listapps" not in line]

    # --- 許可した動詞が通ること ----------------------------------------
    def test_status_lists_allowed_verbs(self):
        os.environ["GITHUB_RUN_ID"] = "123456789"
        try:
            with urllib.request.urlopen(self.base_url + "/status", timeout=10) as response:
                body = json.loads(response.read().decode("utf-8"))
        finally:
            del os.environ["GITHUB_RUN_ID"]
        self.assertEqual(response.status, 200)
        self.assertEqual(body["slots"], len(SLOT_UDIDS))
        self.assertEqual(body["run_id"], "123456789")
        self.assertEqual(
            body["verbs"],
            sorted(["relaunch", "push", "record/start", "record/stop", "record/download", "privacy", "status_bar"]),
        )

    def test_start_agentd_expects_served_verbs(self):
        # start-agentd.sh は /status の verbs が一覧と一致した時だけ起動できたと判定するため、食い違うとセッションが開かない
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "start-agentd.sh"), encoding="utf-8") as f:
            match = re.search(r"expected_verbs = sorted\((\[[^\]]*\])\)", f.read())
        self.assertIsNotNone(match)
        with urllib.request.urlopen(self.base_url + "/status", timeout=10) as response:
            self.assertEqual(json.loads(response.read().decode("utf-8"))["verbs"], sorted(ast.literal_eval(match.group(1))))

    def test_relaunch_terminates_then_launches_with_args(self):
        status, body = self.post("/v1/relaunch", {"slot": 1, "args": ["-UITEST", "1"]})
        self.assertEqual(status, 200, body)
        self.assertEqual(
            self.simctl_calls(),
            [
                f"simctl terminate {SLOT_UDIDS[1]} {USER_BUNDLE_ID}",
                f"simctl launch {SLOT_UDIDS[1]} {USER_BUNDLE_ID} -UITEST 1",
            ],
        )

    def test_push_writes_payload_file_and_removes_it(self):
        status, body = self.post("/v1/push", {"payload": {"aps": {"alert": "hello"}}})
        self.assertEqual(status, 200, body)
        call = self.simctl_calls()[0]
        self.assertTrue(call.startswith(f"simctl push {SLOT_UDIDS[0]} {USER_BUNDLE_ID} "), call)
        payload_path = call.split(" ")[-1]
        self.assertFalse(os.path.exists(payload_path))

    def test_privacy_grants_listed_service(self):
        status, body = self.post("/v1/privacy", {"action": "grant", "service": "photos"})
        self.assertEqual(status, 200, body)
        self.assertEqual(
            self.simctl_calls(), [f"simctl privacy {SLOT_UDIDS[0]} grant photos {USER_BUNDLE_ID}"]
        )

    def test_status_bar_override_and_clear(self):
        status, body = self.post("/v1/status_bar", {"time": "09:41", "batteryLevel": 100})
        self.assertEqual(status, 200, body)
        self.assertEqual(
            self.simctl_calls(),
            [f"simctl status_bar {SLOT_UDIDS[0]} override --time 09:41 --batteryLevel 100"],
        )
        status, body = self.post("/v1/status_bar", {"action": "clear"})
        self.assertEqual(status, 200, body)

    def test_record_start_then_stop(self):
        status, body = self.post("/v1/record/start", {})
        self.assertEqual(status, 200, body)
        recording_id = body["recordingId"]
        status, body = self.post("/v1/record/stop", {"recordingId": recording_id})
        self.assertEqual(status, 200, body)
        self.assertGreater(body["bytes"], 0)

    def download(self, body, headers=None):
        """POST /v1/record/download を送り、(HTTP ステータス, Content-Type, 応答の本文の bytes) を返す"""
        request = urllib.request.Request(
            self.base_url + "/v1/record/download",
            data=json.dumps(body).encode("utf-8"),
            headers=self.auth_headers() if headers is None else headers,
            method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                return response.status, response.headers.get("Content-Type"), response.read()
        except urllib.error.HTTPError as error:
            with error:
                return error.code, error.headers.get("Content-Type"), error.read()

    def recorded_and_stopped(self):
        """録画を開始して止め、record/stop の応答と recordingId を返す"""
        _, started = self.post("/v1/record/start", {})
        status, stopped = self.post("/v1/record/stop", {"recordingId": started["recordingId"]})
        self.assertEqual(status, 200, stopped)
        return started["recordingId"], stopped

    def test_record_download_returns_stopped_recording(self):
        recording_id, stopped = self.recorded_and_stopped()
        with open(stopped["path"], "rb") as f:
            expected = f.read()
        status, content_type, video = self.download({"recordingId": recording_id})
        self.assertEqual(status, 200, video)
        self.assertEqual(content_type, "video/mp4")
        self.assertEqual(video, expected)
        self.assertEqual(len(video), stopped["bytes"])

    def test_record_download_larger_than_one_chunk(self):
        # 1 回の読み出しに収まらない録画も、欠けずに最後まで返す
        recording_id, stopped = self.recorded_and_stopped()
        expected = os.urandom(agentd_module.RECORD_DOWNLOAD_CHUNK_BYTES * 2 + 7)
        with open(stopped["path"], "wb") as f:
            f.write(expected)
        status, _, video = self.download({"recordingId": recording_id})
        self.assertEqual(status, 200)
        self.assertEqual(video, expected)

    def open_download(self, recording_id):
        """record/download を送って応答のヘッダーまで受け、(接続, 応答) を返す。本文の読み出しと接続を閉じるのは呼び出し側"""
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_address[1], timeout=10)
        connection.request(
            "POST", "/v1/record/download", body=json.dumps({"recordingId": recording_id}), headers=self.auth_headers(),
        )
        return connection, connection.getresponse()

    def large_stopped_recording(self):
        """ソケットの送信バッファに収まらない大きさの停止済みの録画を作り、(recordingId, 動画の bytes) を返す"""
        recording_id, stopped = self.recorded_and_stopped()
        video = os.urandom(16 * 1024 * 1024)
        with open(stopped["path"], "wb") as f:
            f.write(video)
        return recording_id, video

    def test_record_download_completes_after_recording_is_evicted(self):
        # 取り出しの途中で保持の上限により一覧から消され runner から削除されても、開いたファイルを最後まで送る
        recording_id, expected = self.large_stopped_recording()
        connection, response = self.open_download(recording_id)
        try:
            self.assertEqual(response.status, 200)
            head = response.read(64 * 1024)
            agentd_module.MAX_FINISHED_RECORDINGS = 1
            try:
                self.recorded_and_stopped()
            finally:
                agentd_module.MAX_FINISHED_RECORDINGS = ORIGINAL_MAX_FINISHED_RECORDINGS
            self.assertFalse(os.path.exists(os.path.join(self.work_dir, f"agentd-record-{recording_id}.mp4")))
            self.assertEqual(head + response.read(), expected)
        finally:
            connection.close()
        status, _, _ = self.download({"recordingId": recording_id})
        self.assertEqual(status, 404)

    def test_record_download_audits_bytes_sent_when_client_disconnects(self):
        recording_id, expected = self.large_stopped_recording()
        connection, response = self.open_download(recording_id)
        response.read(64 * 1024)
        response.close()
        connection.close()
        deadline = time.monotonic() + 10
        while True:
            entries = self.download_audit_entries(recording_id)
            if entries or time.monotonic() > deadline:
                break
            time.sleep(0.05)
        self.assertEqual(len(entries), 1, entries)
        self.assertEqual(entries[0]["detail"]["bytes"], len(expected))
        self.assertLess(entries[0]["detail"]["sent"], len(expected))

    def test_record_download_closes_connection_when_read_fails_midway(self):
        # 本文の途中で動画の読み出しが失敗したら、エラーの応答を本文に混ぜずに接続を閉じ、短い本文で失敗を知らせる
        recording_id, expected = self.large_stopped_recording()

        class FailingVideo:
            """1 回目の読み出しだけ成功し、2 回目で OSError を送出する動画のファイル"""

            def __init__(self, path):
                """path の動画を読み出し用に開く"""
                self.file = open(path, "rb")

            def read(self, size):
                """先頭からの読み出しは size バイトまで返し、2 回目以降の読み出しでは OSError を送出する"""
                if self.file.tell() > 0:
                    raise OSError("disk read failed")
                return self.file.read(size)

            def fileno(self):
                """開いた動画のファイル記述子 (agentd がサイズを os.fstat で取る)"""
                return self.file.fileno()

            def __enter__(self):
                """with の対象として自分を返す"""
                return self

            def __exit__(self, *exc):
                """開いた動画を閉じる"""
                self.file.close()

        # agentd は監査ログの書き込みにも open を使うため、録画の読み出しだけを差し替える
        agentd_module.open = lambda path, *args, **kwargs: (
            FailingVideo(path) if str(path).endswith(".mp4") else open(path, *args, **kwargs)
        )
        try:
            connection, response = self.open_download(recording_id)
            try:
                self.assertEqual(response.status, 200)
                with self.assertRaises(http.client.IncompleteRead) as raised:
                    response.read()
            finally:
                connection.close()
        finally:
            del agentd_module.open
        self.assertEqual(raised.exception.partial, expected[:agentd_module.RECORD_DOWNLOAD_CHUNK_BYTES])
        deadline = time.monotonic() + 5
        while not self.download_audit_entries(recording_id) and time.monotonic() < deadline:
            time.sleep(0.05)
        entries = self.download_audit_entries(recording_id)
        self.assertEqual(len(entries), 1, entries)
        self.assertEqual(entries[0]["status"], 500)
        self.assertEqual(entries[0]["detail"]["sent"], agentd_module.RECORD_DOWNLOAD_CHUNK_BYTES)

    def download_audit_entries(self, recording_id):
        """監査ログのうち、この recordingId の record/download の行"""
        with open(os.path.join(self.work_dir, "agentd-audit.log"), encoding="utf-8") as f:
            return [
                entry for entry in (json.loads(line) for line in f if line.strip())
                if entry.get("verb") == "record/download" and isinstance(entry.get("detail"), dict)
                and entry["detail"].get("recordingId") == recording_id
            ]

    def test_record_download_requires_token_and_rejects_browsers(self):
        recording_id, _ = self.recorded_and_stopped()
        status, _, _ = self.download({"recordingId": recording_id}, headers={"Content-Type": "application/json"})
        self.assertEqual(status, 401)
        status, _, _ = self.download({"recordingId": recording_id}, headers={**self.auth_headers(), "Origin": "http://evil.example"})
        self.assertEqual(status, 403)

    def test_record_download_rejects_running_recording(self):
        _, started = self.post("/v1/record/start", {})
        try:
            status, _, body = self.download({"recordingId": started["recordingId"]})
            self.assertEqual(status, 409, body)
        finally:
            self.post("/v1/record/stop", {"recordingId": started["recordingId"]})

    def test_record_download_rejects_recording_being_stopped(self):
        # 停止処理の最中（SIGINT を無視して SIGKILL まで進む間）は、失われた録画 (404) ではなく実行中 (409) として返す
        os.environ["XCRUN_RECORD_IGNORE_SIGINT"] = "1"
        agentd_module.RECORD_STOP_SIGNALS = ((signal.SIGINT, 2), (signal.SIGKILL, 2))
        try:
            _, started = self.post("/v1/record/start", {})
            stopper = threading.Thread(target=self.post, args=("/v1/record/stop", {"recordingId": started["recordingId"]}))
            stopper.start()
            time.sleep(0.5)  # stop が停止処理に入ってから取り出しを投げる
            status, _, body = self.download({"recordingId": started["recordingId"]})
            stopper.join(timeout=15)
        finally:
            agentd_module.RECORD_STOP_SIGNALS = ORIGINAL_STOP_SIGNALS
            os.environ.pop("XCRUN_RECORD_IGNORE_SIGINT", None)
        self.assertEqual(status, 409, body)

    def test_record_download_rejects_ids_other_than_retained_recordings(self):
        # runner の作業ディレクトリのファイルは、録画の ID で保持中のものしか返さない
        with open(os.path.join(self.work_dir, "agentd-record-" + "0" * 32 + ".mp4"), "wb") as f:
            f.write(b"not recorded by agentd")
        cases = [
            ({"recordingId": "0" * 32}, 404),  # 形は正しいが agentd が録っていないファイル
            ({"recordingId": "../agentd-audit"}, 400),
            ({"recordingId": "agentd-audit.log"}, 400),
            ({"recordingId": "A" * 32}, 400),  # uuid4().hex は小文字のみ
            ({"recordingId": "0" * 32 + "\n"}, 400),
            ({"recordingId": 1}, 400),
            ({}, 400),
            ({"recordingId": "0" * 32, "path": "/etc/hosts"}, 400),
        ]
        for body, expected_status in cases:
            with self.subTest(body=body):
                status, content_type, response = self.download(body)
                self.assertEqual(status, expected_status, response)
                self.assertTrue(content_type.startswith("application/json"), content_type)

    def test_record_download_rejects_recording_beyond_retention(self):
        agentd_module.MAX_FINISHED_RECORDINGS = 1
        try:
            evicted_id, _ = self.recorded_and_stopped()
            retained_id, _ = self.recorded_and_stopped()
        finally:
            agentd_module.MAX_FINISHED_RECORDINGS = ORIGINAL_MAX_FINISHED_RECORDINGS
        status, _, _ = self.download({"recordingId": evicted_id})
        self.assertEqual(status, 404)
        status, _, _ = self.download({"recordingId": retained_id})
        self.assertEqual(status, 200)

    def test_record_download_is_audited_without_video_bytes(self):
        recording_id, stopped = self.recorded_and_stopped()
        self.download({"recordingId": recording_id})
        # 監査ログは応答を送り終えた後に書かれるため、この recordingId の行が現れるまで待つ
        deadline = time.monotonic() + 5
        while True:
            entries = self.download_audit_entries(recording_id)
            if entries or time.monotonic() > deadline:
                break
            time.sleep(0.05)
        self.assertEqual(len(entries), 1, entries)
        self.assertEqual(entries[0]["status"], 200)
        self.assertEqual(entries[0]["detail"], {"recordingId": recording_id, "bytes": stopped["bytes"], "sent": stopped["bytes"]})
        self.assertNotIn("fake video", json.dumps(entries[0]))

    def test_finished_recordings_beyond_limit_are_deleted(self):
        # 停止済みの録画を際限なく残すと、10 分以内の録画でも本数で runner のディスクを使い切る
        agentd_module.MAX_FINISHED_RECORDINGS = 2
        paths = []
        try:
            for _ in range(3):
                _, started = self.post("/v1/record/start", {})
                status, stopped = self.post("/v1/record/stop", {"recordingId": started["recordingId"]})
                self.assertEqual(status, 200, stopped)
                paths.append(stopped["path"])
        finally:
            agentd_module.MAX_FINISHED_RECORDINGS = ORIGINAL_MAX_FINISHED_RECORDINGS
        self.assertFalse(os.path.exists(paths[0]))
        self.assertFalse(os.path.exists(paths[0] + ".log"))
        self.assertTrue(all(os.path.exists(path) for path in paths[1:]))

    def test_failed_recording_is_not_retained(self):
        # 開始に失敗した録画を保持枠に数えると、失敗の繰り返しだけで有効な録画が押し出される
        _, ok_recording = self.post("/v1/record/start", {})
        _, ok_stopped = self.post("/v1/record/stop", {"recordingId": ok_recording["recordingId"]})
        retained_before = len(self.server.agentd.finished_recordings)
        os.environ["XCRUN_RECORD_FAIL"] = "1"
        try:
            status, _ = self.post("/v1/record/start", {})
        finally:
            del os.environ["XCRUN_RECORD_FAIL"]
        self.assertEqual(status, 500)
        self.assertEqual(len(self.server.agentd.finished_recordings), retained_before)
        self.assertTrue(os.path.exists(ok_stopped["path"]))

    def test_record_start_replaces_running_recording_on_same_slot(self):
        # recordingId を受け取れなかったクライアントの録画を残さない
        _, first = self.post("/v1/record/start", {"slot": 0})
        _, second = self.post("/v1/record/start", {"slot": 0})
        self.assertNotEqual(first["recordingId"], second["recordingId"])
        status, _ = self.post("/v1/record/stop", {"recordingId": first["recordingId"]})
        self.assertEqual(status, 400)
        status, _ = self.post("/v1/record/stop", {"recordingId": second["recordingId"]})
        self.assertEqual(status, 200)

    def test_record_start_waits_for_slow_stop_on_same_slot(self):
        """停止待ちの最中に同じ slot の start が走ると simctl が Resource busy で失敗するため、
        stop の完了まで start を待たせる"""
        os.environ["XCRUN_RECORD_IGNORE_SIGINT"] = "1"
        agentd_module.RECORD_STOP_SIGNALS = ((signal.SIGINT, 2), (signal.SIGKILL, 2))
        try:
            _, first = self.post("/v1/record/start", {"slot": 0})
            os.environ["XCRUN_RECORD_IGNORE_SIGINT"] = "0"
            stop_finished_at = []

            def stop():
                self.post("/v1/record/stop", {"recordingId": first["recordingId"]})
                stop_finished_at.append(time.monotonic())

            stopper = threading.Thread(target=stop)
            stopper.start()
            time.sleep(0.3)  # stop が停止待ちに入ってから start を投げる
            self.post("/v1/record/start", {"slot": 0})
            start_returned_at = time.monotonic()
            stopper.join(timeout=15)
        finally:
            agentd_module.RECORD_STOP_SIGNALS = ORIGINAL_STOP_SIGNALS
            os.environ.pop("XCRUN_RECORD_IGNORE_SIGINT", None)
        self.assertTrue(stop_finished_at, "stop が完了しなかった")
        self.assertLess(stop_finished_at[0], start_returned_at)

    def test_record_stop_escalates_when_sigint_is_ignored(self):
        os.environ["XCRUN_RECORD_IGNORE_SIGINT"] = "1"
        agentd_module.RECORD_STOP_SIGNALS = (
            (signal.SIGINT, 1), (signal.SIGINT, 1), (signal.SIGTERM, 2), (signal.SIGKILL, 2),
        )
        try:
            _, started = self.post("/v1/record/start", {})
            started_at = time.monotonic()
            status, body = self.post("/v1/record/stop", {"recordingId": started["recordingId"]})
        finally:
            agentd_module.RECORD_STOP_SIGNALS = ORIGINAL_STOP_SIGNALS
            del os.environ["XCRUN_RECORD_IGNORE_SIGINT"]
        # 応答を返さずクライアントをぶら下げたままにしない
        self.assertLess(time.monotonic() - started_at, 10)
        # SIGINT で止まらなかった録画は、ファイルが残っていても成功として返さない
        self.assertEqual(status, 500, body)

    def test_record_start_fails_when_recording_never_starts(self):
        # simctl のプロセスは生きているが録画が始まらない場合を成功として返さない
        os.environ["XCRUN_RECORD_NEVER_READY"] = "1"
        agentd_module.RECORD_READY_TIMEOUT_SECONDS = 2
        try:
            status, body = self.post("/v1/record/start", {})
        finally:
            agentd_module.RECORD_READY_TIMEOUT_SECONDS = ORIGINAL_READY_TIMEOUT_SECONDS
            del os.environ["XCRUN_RECORD_NEVER_READY"]
        self.assertEqual(status, 500, body)

    def test_record_start_failure_is_not_reported_as_success(self):
        os.environ["XCRUN_RECORD_FAIL"] = "1"
        try:
            status, body = self.post("/v1/record/start", {})
        finally:
            del os.environ["XCRUN_RECORD_FAIL"]
        self.assertEqual(status, 500, body)

    # --- ブラウザからの要求（CSRF）が拒否されること ----------------------
    def test_post_without_json_content_type_is_rejected(self):
        # text/plain はブラウザが preflight なしでクロスオリジンに送れる
        for content_type in ("text/plain", "application/x-www-form-urlencoded", "multipart/form-data; boundary=x", None):
            headers = self.auth_headers()
            if content_type is None:
                del headers["Content-Type"]
            else:
                headers["Content-Type"] = content_type
            status, _ = self.post("/v1/privacy", {"action": "grant", "service": "photos"}, headers=headers)
            self.assertEqual(status, 415, content_type)
        self.assertEqual(self.simctl_calls(), [])

    def test_post_with_charset_parameter_is_accepted(self):
        headers = {**self.auth_headers(), "Content-Type": "application/json; charset=utf-8"}
        status, body = self.post("/v1/privacy", {"action": "grant", "service": "photos"}, headers=headers)
        self.assertEqual(status, 200, body)

    def test_post_with_origin_is_rejected(self):
        # 正しいトークンを持っていても、ブラウザが送った要求は通さない
        for origin in ("https://attacker.example", "null", f"http://127.0.0.1:{self.server.server_address[1]}"):
            headers = {**self.auth_headers(), "Origin": origin}
            status, _ = self.post("/v1/privacy", {"action": "grant", "service": "photos"}, headers=headers)
            self.assertEqual(status, 403, origin)
        self.assertEqual(self.simctl_calls(), [])

    def test_post_without_valid_token_is_rejected(self):
        for token in (None, "", "wrong-token", self.server.agentd.token + "x"):
            headers = self.auth_headers()
            if token is None:
                del headers[agentd_module.TOKEN_HEADER]
            else:
                headers[agentd_module.TOKEN_HEADER] = token
            status, _ = self.post("/v1/privacy", {"action": "grant", "service": "photos"}, headers=headers)
            self.assertEqual(status, 401, token)
        self.assertEqual(self.simctl_calls(), [])

    def test_unknown_verb_without_token_is_rejected_before_lookup(self):
        # 認可前に動詞の有無を答えない
        headers = {"Content-Type": "application/json"}
        status, _ = self.post("/v1/spawn", {}, headers=headers)
        self.assertEqual(status, 401)

    def test_token_is_served_to_cli_hosts(self):
        port = self.server.server_address[1]
        for host in (f"127.0.0.1:{port}", f"100.64.0.1:{port}", f"[fd7a:115c:a1e0::1]:{port}",
                     f"localhost:{port}", f"simtunnel-dev:{port}", f"simtunnel-dev.tail1234.ts.net:{port}"):
            status, body = self.get_token({"Host": host})
            self.assertEqual(status, 200, host)
            self.assertEqual(body["token"], self.server.agentd.token, host)

    def test_token_is_not_served_to_browsers(self):
        port = self.server.server_address[1]
        cases = [
            # クロスオリジンの fetch
            {"Host": f"127.0.0.1:{port}", "Origin": "https://attacker.example"},
            # DNS rebinding で attacker のドメイン名のまま agentd に届いた要求
            {"Host": f"attacker.example:{port}"},
            {"Host": f"simtunnel-dev.attacker.example:{port}"},
            {"Host": ""},
        ]
        for headers in cases:
            status, body = self.get_token(headers)
            self.assertEqual(status, 403, headers)
            self.assertNotIn("token", body, headers)

    def test_token_is_not_written_to_audit_log(self):
        self.get_token({"Host": "127.0.0.1"})
        self.post("/v1/privacy", {"action": "grant", "service": "photos"})
        with open(os.path.join(self.work_dir, "agentd-audit.log"), encoding="utf-8") as f:
            self.assertNotIn(self.server.agentd.token, f.read())

    # --- 許可外・不正入力が 4xx で拒否されること ------------------------
    def test_unknown_verb_is_rejected(self):
        for path in ("/v1/spawn", "/v1/openurl", "/v1/keychain", "/v1/addmedia"):
            status, _ = self.post(path, {})
            self.assertEqual(status, 404, path)
        self.assertEqual(self.simctl_calls(), [])

    def test_udid_in_body_is_rejected(self):
        status, _ = self.post("/v1/relaunch", {"udid": "ATTACKER-UDID"})
        self.assertEqual(status, 400)
        self.assertEqual(self.simctl_calls(), [])

    def test_out_of_range_slot_is_rejected(self):
        for slot in (-1, len(SLOT_UDIDS), "0", True):
            status, _ = self.post("/v1/relaunch", {"slot": slot})
            self.assertEqual(status, 400, slot)
        self.assertEqual(self.simctl_calls(), [])

    def test_trailing_newline_in_validated_values_is_rejected(self):
        # 末尾改行を許すと、想定と違う argv / 表示状態のまま 200 を返してしまう
        status, _ = self.post("/v1/status_bar", {"time": "09:41\n"})
        self.assertEqual(status, 400)
        status, _ = self.post("/v1/relaunch", {"bundleId": "com.example.sample\n"})
        self.assertEqual(status, 400)
        self.assertEqual(self.simctl_calls(), [])

    def test_bundle_id_outside_session_is_rejected(self):
        status, _ = self.post("/v1/relaunch", {"bundleId": "com.apple.Maps"})
        self.assertEqual(status, 403)
        self.assertEqual(self.simctl_calls(), [])

    def test_xctest_runner_is_not_operable(self):
        # WDA / maestro のドライバを terminate できるとセッション自体を殺せてしまう
        status, _ = self.post("/v1/relaunch", {"bundleId": "com.facebook.WebDriverAgentRunner.xctrunner"})
        self.assertEqual(status, 403)
        self.assertEqual(self.simctl_calls(), [])

    def test_invalid_launch_args_are_rejected(self):
        for args in (
            ["; rm -rf /"],
            ["--path /etc/passwd"],
            ["$(whoami)"],
            ["-UITEST\n"],  # Python の $ は末尾改行の直前にも一致するため fullmatch で弾く
            ["\n"],
            ["a" * (agentd_module.MAX_LAUNCH_ARG_LENGTH + 1)],
            ["ok"] * (agentd_module.MAX_LAUNCH_ARGS + 1),
            "not-a-list",
            [1],
        ):
            status, _ = self.post("/v1/relaunch", {"args": args})
            self.assertEqual(status, 400, args)
        self.assertEqual(self.simctl_calls(), [])

    def test_nan_and_infinity_in_body_are_rejected(self):
        # Python の json.loads は NaN / Infinity を受け付けるが JSON の仕様外で、simctl に渡す payload も壊れる
        for raw in (b'{"payload": {"aps": {"badge": NaN}}}', b'{"payload": {"aps": {"badge": Infinity}}}', b'{"slot": -Infinity}'):
            request = urllib.request.Request(
                self.base_url + "/v1/push", data=raw, headers=self.auth_headers(), method="POST",
            )
            with self.assertRaises(urllib.error.HTTPError) as raised:
                urllib.request.urlopen(request, timeout=10)
            self.assertEqual(raised.exception.code, 400, raw)
        self.assertEqual(self.simctl_calls(), [])

    def test_unknown_keys_are_rejected(self):
        status, _ = self.post("/v1/relaunch", {"env": {"DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib"}})
        self.assertEqual(status, 400)
        self.assertEqual(self.simctl_calls(), [])

    def test_invalid_push_payload_is_rejected(self):
        for payload in (
            "not-an-object",
            {},
            {"aps": "not-an-object"},
            {"aps": {}, "Simulator Target Bundle": "com.apple.Maps"},
            {"aps": {"a": {"b": {"c": {"d": {"e": {"f": {"g": 1}}}}}}}},
            # 1e400 は json.loads で float('inf') になり、dump すると仕様外の JSON になる
            {"aps": {"badge": 1e400}},
        ):
            status, _ = self.post("/v1/push", {"payload": payload})
            self.assertEqual(status, 400, payload)
        self.assertEqual(self.simctl_calls(), [])

    def test_invalid_privacy_and_status_bar_values_are_rejected(self):
        cases = [
            ("/v1/privacy", {"action": "grant", "service": "keychain"}),
            ("/v1/privacy", {"action": "spawn", "service": "photos"}),
            ("/v1/status_bar", {"time": "not-a-time"}),
            ("/v1/status_bar", {"time": "24:00"}),
            ("/v1/status_bar", {"time": "12:60"}),
            ("/v1/status_bar", {"time": "99:99"}),
            ("/v1/status_bar", {"wifiBars": 99}),
            ("/v1/status_bar", {"action": "override"}),
        ]
        for path, body in cases:
            status, _ = self.post(path, body)
            self.assertEqual(status, 400, (path, body))
        self.assertEqual(self.simctl_calls(), [])

    def test_oversized_and_malformed_bodies_are_rejected(self):
        request = urllib.request.Request(
            self.base_url + "/v1/push",
            data=b"x" * (agentd_module.MAX_BODY_BYTES + 1),
            headers=self.auth_headers(),
            method="POST",
        )
        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(request, timeout=10)
        with caught.exception:
            self.assertEqual(caught.exception.code, 413)

        request = urllib.request.Request(
            self.base_url + "/v1/push", data=b"{not json", headers=self.auth_headers(), method="POST",
        )
        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(request, timeout=10)
        with caught.exception:
            self.assertEqual(caught.exception.code, 400)

    def test_missing_or_invalid_content_length_is_rejected(self):
        # 本文を読めない形式のまま既定値で動詞を実行しない
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_address[1], timeout=10)
        connection.putrequest("POST", "/v1/relaunch", skip_accept_encoding=True)
        self.put_auth_headers(connection)
        connection.endheaders()  # Content-Length も Transfer-Encoding も無い
        self.assertEqual(connection.getresponse().status, 411)
        connection.close()

        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_address[1], timeout=10)
        connection.putrequest("POST", "/v1/relaunch", skip_accept_encoding=True)
        self.put_auth_headers(connection)
        connection.putheader("Content-Length", "-1")
        connection.endheaders()
        self.assertEqual(connection.getresponse().status, 400)
        connection.close()
        self.assertEqual(self.simctl_calls(), [])

    def test_chunked_body_is_rejected(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_address[1], timeout=10)
        connection.putrequest("POST", "/v1/relaunch", skip_accept_encoding=True)
        self.put_auth_headers(connection)
        connection.putheader("Transfer-Encoding", "chunked")
        connection.endheaders()
        connection.send(b"2\r\n{}\r\n0\r\n\r\n")
        self.assertEqual(connection.getresponse().status, 400)
        connection.close()
        self.assertEqual(self.simctl_calls(), [])

    def test_status_bar_clear_with_override_options_is_rejected(self):
        # 「設定できたつもりで実際は全解除」になる指定を成功にしない
        status, _ = self.post("/v1/status_bar", {"action": "clear", "batteryLevel": 100})
        self.assertEqual(status, 400)
        self.assertEqual(self.simctl_calls(), [])

    def test_get_on_unknown_path_is_rejected(self):
        request = urllib.request.Request(self.base_url + "/v1/relaunch", method="GET")
        with self.assertRaises(urllib.error.HTTPError) as caught:
            urllib.request.urlopen(request, timeout=10)
        with caught.exception:
            self.assertEqual(caught.exception.code, 404)

    # --- 監査ログ -------------------------------------------------------
    def test_calls_are_recorded_in_audit_log(self):
        self.post("/v1/privacy", {"action": "grant", "service": "photos"})
        with open(os.path.join(self.work_dir, "agentd-audit.log"), encoding="utf-8") as f:
            entries = [json.loads(line) for line in f if line.strip()]
        self.assertTrue(any(entry.get("verb") == "privacy" and entry.get("status") == 200 for entry in entries))


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
