"""Unit & integration tests for python/server.py HTTP security, SSE, and stdio."""

from __future__ import annotations

import copy
import http.client
import json
import os
import queue
import re
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import server


class TestHTTPAndSecurity(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.events: list[dict] = []
        self.session = server.NotebookSession(emit_fn=self.events.append)
        self.session.notebook_dir = self.tmpdir.name
        self.httpd = server.start_http_server(self.session)
        self.port = self.session.port
        self.token = self.session.token

    def tearDown(self):
        self.session.close()
        self.httpd.shutdown()
        self.httpd.server_close()
        self.tmpdir.cleanup()

    def _req(self, method: str, path: str, headers=None, body=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            conn.request(method, path, body=body, headers=headers or {})
            resp = conn.getresponse()
            data = resp.read()
            return resp.status, data, dict(resp.getheaders())
        finally:
            conn.close()

    def test_rejects_bad_host_and_missing_token(self):
        st, _, _ = self._req("GET", f"/?token={self.token}", headers={"Host": "evil.com:1"})
        self.assertEqual(st, 403)
        st, _, _ = self._req("GET", "/")
        self.assertEqual(st, 403)
        st, _, _ = self._req("GET", "/?token=wrong")
        self.assertEqual(st, 403)
        st, body, headers = self._req("GET", f"/?token={self.token}")
        self.assertEqual(st, 200)
        self.assertIn(b"EventSource", body)
        nonce = re.search(rb'<script nonce="([^"]+)">', body).group(1).decode()
        self.assertIn(f"script-src 'nonce-{nonce}'", headers.get("Content-Security-Policy"))

    def test_post_action_checks_origin_and_emits_jump(self):
        payload = json.dumps(
            {"action": "jump", "kind": "file", "path": "/a.py", "line": 7}
        ).encode()
        st, _, _ = self._req("POST", f"/action?token={self.token}", body=payload)
        self.assertEqual(st, 403)

        st, _, _ = self._req(
            "POST",
            f"/action?token={self.token}",
            headers={"Origin": "http://evil.com"},
            body=payload,
        )
        self.assertEqual(st, 403)

        st, _, _ = self._req(
            "POST",
            f"/action?token={self.token}",
            headers={"Origin": f"http://127.0.0.1:{self.port}"},
            body=payload,
        )
        self.assertEqual(st, 200)
        self.assertTrue(
            any(
                e.get("type") == "open_file" and e.get("path") == "/a.py" and e.get("line") == 7
                for e in self.events
            )
        )

    def test_asset_blocks_path_traversal_and_serves_inside_dir(self):
        for name in ("pic.png", "notes.txt"):
            with open(os.path.join(self.tmpdir.name, name), "wb") as fh:
                fh.write(b"hello-asset")

        st, data, headers = self._req("GET", f"/asset?path=pic.png&token={self.token}")
        self.assertEqual(st, 200)
        self.assertEqual(data, b"hello-asset")
        self.assertEqual(headers.get("Content-Security-Policy"), "sandbox")
        st, _, _ = self._req("GET", f"/asset?path=notes.txt&token={self.token}")
        self.assertEqual(st, 403)

        st, _, _ = self._req("GET", f"/asset?path=../../etc/passwd&token={self.token}")
        self.assertEqual(st, 403)

        outside = tempfile.NamedTemporaryFile(delete=False, suffix=".png")
        outside.write(b"secret")
        outside.close()
        try:
            link_path = os.path.join(self.tmpdir.name, "escape.png")
            os.symlink(outside.name, link_path)
            st, _, _ = self._req("GET", f"/asset?path=escape.png&token={self.token}")
            self.assertEqual(st, 403)
        finally:
            os.unlink(outside.name)

    def test_asset_serves_project_images_with_preview_html(self):
        root = self.tmpdir.name
        os.mkdir(os.path.join(root, ".git"))
        os.mkdir(os.path.join(root, "assets"))
        os.mkdir(os.path.join(root, "week1"))
        with open(os.path.join(root, "assets", "pic.png"), "wb") as fh:
            fh.write(b"png")
        self.session.notebook_dir = os.path.join(root, "week1")

        st, _, _ = self._req("GET", f"/asset?path=../assets/pic.png&token={self.token}")
        self.assertEqual(st, 403)
        self.session.preview_html = True
        st, data, _ = self._req("GET", f"/asset?path=../assets/pic.png&token={self.token}")
        self.assertEqual((st, data), (200, b"png"))

    def test_line_sync_cursor_and_preview_scroll(self):
        sent = []
        self.session.broadcast_sse = lambda event, data: sent.append(json.loads(data))
        cursor = {"index": 1, "line": 3, "lines": 5, "ratio": 0.4, "follow": True}
        scroll = {"action": "scroll", "index": 1, "line": 2, "ratio": 0.5}
        self.session.cmd_cursor(cursor)
        self.assertFalse(self.session.handle_browser_action(scroll)["ok"])

        self.session.line_sync = True
        self.session.cmd_cursor(cursor)
        self.session.cmd_cursor({**cursor, "from": "preview"})
        self.assertTrue(self.session.handle_browser_action(scroll)["ok"])
        self.assertTrue(self.session.handle_browser_action({**scroll, "action": "focus"})["ok"])
        self.assertEqual(sent, [{"index": 1}, cursor, {**cursor, "from": "preview"}])
        self.assertEqual(
            self.events[-2],
            {"type": "preview_line", "source": "scroll", "index": 1, "line": 2, "ratio": 0.5},
        )

    def test_sse_streams_initial_and_cursor_events(self):
        self.session.cmd_render(
            {
                "cells": [{"cell_type": "code", "source": "x = 1"}],
                "dir": self.tmpdir.name,
                "path": os.path.join(self.tmpdir.name, "test.ipynb"),
            }
        )
        received: list[str] = []

        def reader():
            conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
            conn.request("GET", f"/events?token={self.token}")
            resp = conn.getresponse()
            self.assertEqual(resp.status, 200)
            while True:
                line = resp.readline()
                if not line:
                    break
                decoded = line.decode("utf-8", errors="replace")
                received.append(decoded)
                if "event: shutdown" in decoded:
                    break
            conn.close()

        t = threading.Thread(target=reader, daemon=True)
        t.start()
        time.sleep(0.1)
        self.session.cmd_cursor({"index": 0})
        time.sleep(0.05)
        self.session.close()
        t.join(timeout=3)
        joined = "".join(received)
        self.assertIn("event: full", joined)
        self.assertIn("event: cursor", joined)
        self.assertIn("event: shutdown", joined)

    def test_export_sanitizes_content_disposition_and_cmd_export(self):
        nb_path = os.path.join(self.tmpdir.name, 'bad "name" café.ipynb')
        self.session.cmd_render(
            {
                "cells": [
                    {"cell_type": "markdown", "source": "# Hi"},
                    {"cell_type": "code", "source": "a = 1"},
                ],
                "path": nb_path,
            }
        )
        st, body, hdrs = self._req("GET", f"/export?report=1&token={self.token}")
        self.assertEqual(st, 200)
        self.assertIn(b"<h1>Hi</h1>", body)
        self.assertNotIn(b"EventSource", body)
        self.assertNotIn(b'class="cell-input"', body)
        cd = hdrs.get("Content-Disposition", "")
        self.assertIn('filename="bad__name__caf.report.html"', cd)

        res = self.session.cmd_export({"mode": "html"})
        self.assertTrue(res["ok"])
        self.assertTrue(os.path.isfile(res["path"]))

    def test_cmd_sync_reconciles_insert_above_and_remaps_running_msgs(self):
        nb = {
            "cells": [
                {
                    "cell_type": "code",
                    "source": "x = 1",
                    "execution_count": 3,
                    "outputs": [{"output_type": "stream", "name": "stdout", "text": "one\n"}],
                },
                {
                    "cell_type": "code",
                    "source": "y = x + 1",
                    "execution_count": 4,
                    "outputs": [],
                },
            ]
        }
        self.assertTrue(self.session.cmd_render({"notebook": json.dumps(nb)})["ok"])
        self.session._running_msgs["m1"] = {"index": 1, "code_hash": "h", "start_time": 0.0}

        # Insert a brand-new cell at index 0 above existing cells
        res = self.session.cmd_sync(
            {
                "cells": [
                    {"cell_type": "code", "source": "z = 0"},
                    {"cell_type": "code", "source": "x = 1"},
                    {"cell_type": "code", "source": "y = x + 1"},
                ]
            }
        )
        self.assertTrue(res["ok"])
        # Cell 0 is brand-new (no outputs); old cell 0 shifted to 1; old cell 1 shifted to 2
        self.assertIsNone(self.session.cells[0]["execution_count"])
        self.assertEqual(self.session.cells[1]["execution_count"], 3)
        self.assertEqual(len(self.session.cells[1]["outputs"]), 1)
        self.assertEqual(self.session.cells[2]["execution_count"], 4)
        self.assertEqual(self.session.exec_count_to_cell[3], 1)
        self.assertEqual(self.session.exec_count_to_cell[4], 2)
        self.assertEqual(self.session._running_msgs["m1"]["index"], 2)
        self.assertIn(1, self.session.exec_state)
        self.assertIn(2, self.session.exec_state)
        self.assertNotIn(0, self.session.exec_state)

    def test_kernel_death_marks_running_cells_errored_and_idle(self):
        self.session.cmd_render({"cells": [{"cell_type": "code", "source": "1"}]})
        self.session.cells[0]["status"] = "busy"
        self.session._running_msgs["dead1"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        self.events.clear()

        self.session._handle_kernel_death()

        self.assertEqual(self.session.cells[0]["status"], "idle")
        self.assertTrue(self.session.cells[0]["has_error"])
        self.assertEqual(self.session._running_msgs, {})
        self.assertTrue(
            any(
                e.get("type") == "cell_status"
                and e.get("index") == 0
                and e.get("status") == "idle"
                and e.get("has_error") is True
                for e in self.events
            )
        )
        self.assertTrue(
            any(e.get("type") == "kernel" and e.get("running") is False for e in self.events)
        )

    def test_preview_apps_embeds_frames_from_kernel_outputs_only(self):
        _, _, headers = self._req("GET", f"/?token={self.token}")
        self.assertIn("frame-src 'none'", headers["Content-Security-Policy"])

        self.session.preview_apps = True
        frame = '<iframe src="http://127.0.0.1:7860/" width="100%" height="500"></iframe>'
        saved = {"output_type": "display_data", "data": {"text/html": frame}, "metadata": {}}
        self.session.cmd_render(
            {"cells": [{"cell_type": "code", "source": "launch()", "outputs": [saved]}]}
        )
        page = self.session.render_notebook_html()
        self.assertNotIn("<iframe", page)
        self.assertIn('<a href="http://127.0.0.1:7860/"', page)

        self.session._running_msgs["m1"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        self.session._handle_iopub_msg(
            {
                "parent_header": {"msg_id": "m1"},
                "msg_type": "display_data",
                "content": {"data": {"text/html": frame}, "metadata": {}},
            }
        )
        self.assertEqual(self.session.render_notebook_html().count("<iframe"), 1)
        self.assertNotIn("<iframe", self.session.render_page(export=True))
        _, body, headers = self._req("GET", f"/?token={self.token}")
        self.assertIn("frame-src http://127.0.0.1:* ", headers["Content-Security-Policy"])
        nonce = re.search(rb'<script nonce="([^"]+)">', body).group(1)
        self.assertEqual(body.count(b'<script nonce="' + nonce + b'">'), 2)
        self.assertIn(b"moveBefore", body)

    def test_defensive_validation_rejects_malformed_inputs(self):
        self.assertFalse(self.session.cmd_render({"notebook": "[]"})["ok"])
        self.assertFalse(self.session.cmd_sync({"cells": "not-a-list"})["ok"])
        self.assertFalse(self.session.cmd_execute({"index": -1, "code": "1"})["ok"])
        self.assertFalse(self.session.cmd_execute({"index": 10**9, "code": "1"})["ok"])
        self.assertFalse(self.session.cmd_execute({"index": float("inf"), "code": "1"})["ok"])
        self.assertFalse(self.session.dispatch({"type": ["render"]})["ok"])
        self.assertEqual(server.make_handler(self.session).timeout, server.HTTP_TIMEOUT)

    def test_variables_answers_at_once_while_a_cell_runs(self):
        self.session._km = mock.Mock()
        self.session._kc = mock.Mock()
        self.session._running_msgs["m1"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        reply = self.session.cmd_variables({})
        self.session._km = self.session._kc = None
        self.assertFalse(reply["ok"])
        self.assertIn("kernel is busy", reply["error"])

    def test_kernel_that_never_gets_ready_is_shut_down(self):
        km = mock.Mock()
        km.client.return_value.wait_for_ready.side_effect = RuntimeError("timed out")
        fake = mock.Mock(KernelManager=mock.Mock(return_value=km))
        with mock.patch.dict(sys.modules, {"jupyter_client": fake}):
            reply = self.session.cmd_execute({"index": 0, "code": "1"})
        self.assertFalse(reply["ok"])
        km.shutdown_kernel.assert_called_once_with(now=True)
        self.assertIsNone(self.session._km)

    def test_duration_leaves_out_the_time_queued_behind_another_cell(self):
        self.session.cmd_render({"cells": [{"cell_type": "code", "source": "a"}]})
        queued_at = time.monotonic() - 5.0
        self.session._running_msgs["p"] = {"index": 0, "code_hash": "h", "start_time": queued_at}
        for msg_type, content in (
            ("status", {"execution_state": "busy"}),
            ("execute_input", {"execution_count": 1}),
            ("status", {"execution_state": "idle"}),
        ):
            self.session._handle_iopub_msg(
                {"parent_header": {"msg_id": "p"}, "msg_type": msg_type, "content": content}
            )
        self.assertLess(self.session.cells[0]["duration_ms"], 1000)

    def test_queued_run_the_kernel_aborts_leaves_its_cell_as_it_was(self):
        saved = {"output_type": "stream", "name": "stdout", "text": "old\n"}
        self.session.cmd_render(
            {"cells": [{"cell_type": "code", "source": "a", "execution_count": 3, "outputs": [saved]}]}
        )
        self.session._running_msgs["p"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        self.events.clear()
        for state in ("busy", "idle"):
            self.session._handle_iopub_msg(
                {"parent_header": {"msg_id": "p"}, "msg_type": "status", "content": {"execution_state": state}}
            )
        cell = self.session.cells[0]
        self.assertEqual(([saved], 3), (cell["outputs"], cell["execution_count"]))
        done = [e for e in self.events if e.get("type") == "cell_status" and e["status"] == "idle"]
        self.assertTrue(done[-1]["aborted"])


class TestLiveOutputs(unittest.TestCase):
    """cell_outputs reach Neovim while a cell runs only with live_outputs on."""

    def setUp(self):
        # Outputs are mutated in place, so keep each event as it was sent.
        self.events: list[dict] = []
        self.session = server.NotebookSession(
            emit_fn=lambda e: self.events.append(copy.deepcopy(e))
        )
        self.now = 0.0
        self.session._clock = lambda: self.now
        self.session.cmd_render({"cells": [{"cell_type": "code", "source": "a"}]})

    def tearDown(self):
        self.session.close()

    def _iopub(self, msg_type: str, **content):
        self.session._handle_iopub_msg(
            {"parent_header": {"msg_id": "m1"}, "msg_type": msg_type, "content": content}
        )

    def _run_printing(self, lines: int) -> list[list[dict]]:
        """Runs a cell printing {lines} lines a tick apart; the cell_outputs sent before idle."""
        self.session._running_msgs["m1"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        self._iopub("status", execution_state="busy")
        self._iopub("execute_input", execution_count=1)
        for i in range(lines):
            self._iopub("stream", name="stdout", text=f"{i}\n")
            self.now += server.LIVE_OUTPUTS_INTERVAL * 0.6
            self.session._flush_live_outputs()
        running = self._reported()
        self._iopub("status", execution_state="idle")
        return running

    def _reported(self) -> list[dict]:
        return [e for e in self.events if e.get("type") == "cell_outputs"]

    def test_off_by_default_reports_once_at_idle(self):
        self.assertEqual(self._run_printing(4), [])
        reported = self._reported()
        self.assertEqual(len(reported), 1)
        self.assertEqual(reported[0]["outputs"][0]["text"], "0\n1\n2\n3\n")

    def test_reports_while_running_coalesced_per_interval(self):
        self.session.live_outputs = True
        running = self._run_printing(4)
        self.assertEqual([e["outputs"][0]["text"] for e in running], ["0\n1\n", "0\n1\n2\n3\n"])
        self.assertEqual(self._reported()[-1]["outputs"][0]["text"], "0\n1\n2\n3\n")

    def test_preview_renders_a_burst_once_and_ends_on_the_final_state(self):
        sse = self.session.add_sse_client()
        self.session._running_msgs["m1"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        with mock.patch.object(
            server.render, "render_cell_html", wraps=server.render.render_cell_html
        ) as renders:
            self._iopub("status", execution_state="busy")
            for i in range(300):
                self._iopub("display_data", data={"text/html": f"<p>{i}</p>"}, metadata={})
            self.session._flush_preview()
            self.now += server.LIVE_OUTPUTS_INTERVAL
            self.session._flush_preview()
            self._iopub("status", execution_state="idle")
            self.session._flush_preview()
        self.assertLessEqual(renders.call_count, 3)
        self.assertEqual(self.session._preview_due, {})
        event, data = sse.get_nowait()
        self.assertEqual(event, "cell")
        self.assertIn("<p>299</p>", json.loads(data)["html"])


class TestRestart(unittest.TestCase):
    """A restart says which runs it cut and leaves a new kernel up."""

    def setUp(self):
        self.events: list[dict] = []
        self.session = server.NotebookSession(emit_fn=lambda e: self.events.append(copy.deepcopy(e)))
        self.session.cmd_render(
            {"cells": [{"cell_type": "code", "source": "a"}, {"cell_type": "code", "source": "b"}]}
        )

    def tearDown(self):
        self.session.close()

    def test_cut_and_queued_runs_are_not_completed_and_a_kernel_starts(self):
        self.session._running_msgs["m1"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        self.session._running_msgs["m2"] = {"index": 1, "code_hash": "h", "start_time": 0.0}
        for msg_type, content in (
            ("status", {"execution_state": "busy"}),
            ("execute_input", {"execution_count": 1}),
            ("stream", {"name": "stdout", "text": "slow 1\n"}),
        ):
            self.session._handle_iopub_msg(
                {"parent_header": {"msg_id": "m1"}, "msg_type": msg_type, "content": content}
            )
        with mock.patch.object(self.session, "_ensure_kernel") as ensure:
            reply = self.session.cmd_restart({})
        ensure.assert_called_once_with()
        self.assertEqual(reply, {"ok": True, "stopped": [0, 1], "started": True})
        cut = [e for e in self.events if e.get("type") == "cell_outputs"][-1]
        self.assertEqual((cut["index"], cut["execution_count"]), (0, None))
        self.assertEqual(cut["outputs"][0]["text"], "slow 1\n")
        statuses = [e for e in self.events if e.get("type") == "cells_status"][-1]["cells"]
        self.assertEqual([s.get("aborted") for s in statuses], [True, True])

    def test_says_when_the_new_kernel_does_not_start(self):
        with mock.patch.object(self.session, "_ensure_kernel", side_effect=RuntimeError("no kernel")):
            reply = self.session.cmd_restart({})
        self.assertEqual(reply, {"ok": True, "stopped": [], "started": False, "error": "no kernel"})

    def test_a_stopped_kernels_loop_leaves_the_next_kernel_alone(self):
        old_km, new_km = mock.Mock(), mock.Mock()
        self.session._km, self.session._kc = new_km, mock.Mock()
        self.session._handle_kernel_death(old_km)
        self.assertIs(self.session._km, new_km)
        new_km.shutdown_kernel.assert_not_called()
        self.session._km = self.session._kc = None


class TestExecuteReply(unittest.TestCase):
    """The kernel's execute_reply says whether a finished request ran."""

    def setUp(self):
        self.events: list[dict] = []
        self.session = server.NotebookSession(emit_fn=lambda e: self.events.append(copy.deepcopy(e)))
        old = {"output_type": "stream", "name": "stdout", "text": "old\n"}
        self.session.cmd_render(
            {"cells": [{"cell_type": "code", "source": "x = 1", "execution_count": 7, "outputs": [old]}]}
        )
        self.replies: list[dict] = []
        self.kc = mock.Mock()
        self.kc.get_shell_msg.side_effect = self._shell_msg
        self.session._kc = self.kc

    def tearDown(self):
        self.session._kc = self.session._km = None
        self.session.close()

    def _shell_msg(self, timeout: float) -> dict:
        if not self.replies:
            raise queue.Empty
        return self.replies.pop(0)

    def _reply(self, status: str, **content):
        content["status"] = status
        self.replies.append(
            {"msg_type": "execute_reply", "parent_header": {"msg_id": "p"}, "content": content}
        )

    def _queue(self):
        self.session._running_msgs["p"] = {"index": 0, "code_hash": "h", "start_time": 0.0}

    def _run(self, *msgs: tuple[str, dict]) -> dict:
        busy, idle = ("status", {"execution_state": "busy"}), ("status", {"execution_state": "idle"})
        for msg_type, content in (busy, *msgs, idle):
            msg = {"parent_header": {"msg_id": "p"}, "msg_type": msg_type, "content": content}
            self.session._await_execute_reply(self.kc, msg)
            self.session._handle_iopub_msg(msg)
        return [e for e in self.events if e.get("type") == "cell_status"][-1]

    def test_silent_cell_on_a_kernel_without_execute_input_ran(self):
        self._queue()
        self._reply("ok", execution_count=3)
        status = self._run()
        self.assertNotIn("aborted", status)
        self.assertEqual(status["execution_count"], 3)
        self.assertEqual(self.session.cells[0]["outputs"], [])

    def test_cell_that_catches_the_interrupt_ran(self):
        self._queue()
        self.session._running_msgs["p"]["interrupted"] = True
        self._reply("ok", execution_count=8)
        caught = ("stream", {"name": "stdout", "text": "caught\n"})
        status = self._run(("execute_input", {"execution_count": 8}), caught)
        self.assertNotIn("aborted", status)
        self.assertEqual((status["execution_count"], status["has_error"]), (8, False))

    def test_aborted_reply_leaves_the_cell_as_it_was(self):
        self._queue()
        self._reply("aborted")
        status = self._run()
        self.assertTrue(status["aborted"])
        self.assertEqual(status["execution_count"], 7)
        self.assertEqual(self.session.cells[0]["outputs"][0]["text"], "old\n")

    def test_without_a_reply_an_interrupt_with_no_error_means_the_code_did_not_run(self):
        self._queue()
        self.session._km = mock.Mock()
        self.assertTrue(self.session.cmd_interrupt({})["ok"])
        with mock.patch.object(server, "EXECUTE_REPLY_WAIT", 0.05):
            status = self._run(("execute_input", {"execution_count": 8}))
        self.assertTrue(status["aborted"])
        self.assertIsNone(status["execution_count"])


class TestInputRequest(unittest.TestCase):
    """input() reaches Neovim and the preview; the first answer goes to the kernel."""

    def setUp(self):
        self.events: list[dict] = []
        self.session = server.NotebookSession(emit_fn=self.events.append)
        self.session._kc = mock.Mock()

    def tearDown(self):
        self.session._kc = None
        self.session.close()

    def _ask(self, request: str):
        self.session._handle_stdin_msg(
            {
                "msg_type": "input_request",
                "header": {"msg_id": request},
                "parent_header": {"msg_id": "run-1"},
                "content": {"prompt": "name? ", "password": False},
            }
        )

    def test_first_answer_wins(self):
        self._ask("req-1")
        self.assertIn({"type": "input_request", "request": "req-1", "prompt": "name? ", "password": False}, self.events)
        self.assertTrue(self.session.cmd_input({"value": "Ada", "request": "req-1"})["ok"])
        late = self.session.handle_browser_action({"action": "stdin", "value": "Bob", "request": "req-1"})
        self.assertFalse(late["ok"])
        self.session._kc.input.assert_called_once_with("Ada")
        self.assertIn({"type": "input_done", "request": "req-1"}, self.events)

    def test_answer_meant_for_an_earlier_request_is_dropped(self):
        self._ask("req-1")
        self.session.cmd_input({"value": "Ada", "request": "req-1"})
        self._ask("req-2")
        self.assertFalse(self.session.cmd_input({"value": "late", "request": "req-1"})["ok"])
        self.assertEqual([mock.call("Ada")], self.session._kc.input.call_args_list)


class TestEventMailbox(unittest.TestCase):
    def test_a_stalled_client_keeps_only_the_latest_render_of_each_cell(self):
        session = server.NotebookSession(emit_fn=lambda _e: None)
        session.cmd_render({"cells": [{"cell_type": "code", "source": "a"}, {"cell_type": "code", "source": "b"}]})
        q = session.add_sse_client()
        for _ in range(300):
            session._broadcast_cell(0)
        session._broadcast_cell(1)
        session.cmd_print({})
        session.cells[0]["source"] = "final"
        session._broadcast_cell(0)
        events = []
        while True:
            try:
                events.append(q.get_nowait())
            except queue.Empty:
                break
        session.close()
        self.assertEqual(["cell", "print", "cell"], [event for event, _data in events])
        self.assertEqual(1, json.loads(events[0][1])["index"])
        self.assertIn("final", events[2][1])


class TestStreamText(unittest.TestCase):
    """Stream text is stored as a terminal shows it, as Jupyter does."""

    def test_progress_frames_overwritten_by_carriage_returns_are_dropped(self):
        text = ""
        for i in range(2000):
            text = server._append_stream(text, f"\r{i:5d}/2000")
        self.assertEqual(server._append_stream(text, " done\n"), " 1999/2000 done\n")

    def test_same_text_whatever_the_chunks(self):
        raw = "a\r\nloading 10%\rloading 100%\nab\bc 1\r 2\nlast\rpar"
        shown = "a\nloading 100%\n 2 1\npart\rpar"
        for cut in range(len(raw) + 1):
            for cut2 in range(cut, len(raw) + 1):
                text = ""
                for chunk in (raw[:cut], raw[cut:cut2], raw[cut2:]):
                    text = server._append_stream(text, chunk)
                self.assertEqual(text, shown, (cut, cut2))

    def test_wide_characters_and_escape_codes(self):
        self.assertEqual(server._append_stream("", "日本語\rab\n"), "ab本語\n")
        colored = "".join(f"\r\x1b[32m{p:3d}%\x1b[0m" for p in range(0, 101, 10))
        self.assertEqual(server._append_stream("", colored + "\n"), "\x1b[32m100%\x1b[0m\n")


class TestStdioProtocol(unittest.TestCase):
    def _spawn(self, *args: str):
        server_py = os.path.join(
            os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "server.py"
        )
        return subprocess.Popen(
            [sys.executable, "-u", server_py, *args],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )

    def test_fixed_port_binds_and_a_taken_port_is_reported(self):
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        first = self._spawn("--port", str(port))
        try:
            assert first.stdout
            ready = json.loads(first.stdout.readline())
            self.assertEqual((ready["type"], ready["port"]), ("ready", port))

            second = self._spawn("--port", str(port))
            out, _ = second.communicate(timeout=10)
            self.assertEqual(second.returncode, 2)
            fatal = json.loads(out.splitlines()[0])
            self.assertEqual(fatal["type"], "fatal")
            self.assertIn(f"port {port} is already in use", fatal["error"])
        finally:
            first.terminate()
            first.communicate(timeout=10)

    def test_stdio_ready_sync_dag_query_and_clean_eof_exit(self):
        proc = self._spawn()
        assert proc.stdin and proc.stdout
        ready = json.loads(proc.stdout.readline())
        self.assertEqual(ready["type"], "ready")
        self.assertIsInstance(ready["port"], int)
        self.assertTrue(ready["token"])

        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {},
            "cells": [
                {"cell_type": "code", "source": "x = 1", "execution_count": 1, "outputs": []},
                {"cell_type": "code", "source": "y = x + 1", "execution_count": 2, "outputs": []},
            ],
        }
        proc.stdin.write(json.dumps({"id": 1, "type": "render", "notebook": json.dumps(nb)}) + "\n")
        proc.stdin.flush()

        def read_until_response(req_id: int):
            events = []
            while True:
                line = proc.stdout.readline()
                self.assertTrue(line, "unexpected EOF from server")
                msg = json.loads(line)
                if msg.get("type") == "response" and msg.get("id") == req_id:
                    return msg, events
                events.append(msg)

        resp1, ev1 = read_until_response(1)
        self.assertTrue(resp1["ok"])
        self.assertTrue(any(e["type"] == "dag_status" for e in ev1))

        proc.stdin.write(
            json.dumps(
                {
                    "id": 2,
                    "type": "sync",
                    "cells": [
                        {"cell_type": "code", "source": "x = 99"},
                        {"cell_type": "code", "source": "y = x + 1"},
                    ],
                }
            )
            + "\n"
        )
        proc.stdin.flush()
        resp2, ev2 = read_until_response(2)
        self.assertTrue(resp2["ok"])
        dag_ev = [e for e in ev2 if e["type"] == "dag_status"][-1]
        self.assertIn("0", dag_ev["stale"])
        self.assertIn("1", dag_ev["stale"])

        proc.stdin.write(
            json.dumps({"id": 3, "type": "dag_query", "kind": "affected", "index": 0}) + "\n"
        )
        proc.stdin.flush()
        resp3, _ = read_until_response(3)
        self.assertEqual(resp3["indices"], [0, 1])

        proc.stdin.close()
        self.assertEqual(proc.wait(timeout=5), 0)
        proc.stdout.close()
        proc.stderr.close()

    def test_sigterm_exits_cleanly_without_deadlock(self):
        proc = self._spawn()
        assert proc.stdin and proc.stdout
        ready = json.loads(proc.stdout.readline())
        self.assertEqual(ready["type"], "ready")

        proc.send_signal(signal.SIGTERM)
        rc = proc.wait(timeout=5)
        self.assertEqual(rc, 0)
        proc.stdin.close()
        proc.stdout.close()
        proc.stderr.close()


if __name__ == "__main__":
    unittest.main()
