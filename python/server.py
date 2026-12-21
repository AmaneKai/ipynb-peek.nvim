#!/usr/bin/env python3
"""Featherweight stdlib ThreadingHTTPServer + SSE + jupyter_client backend."""

from __future__ import annotations

import argparse
import errno
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import os
import queue
import re
import secrets
import signal
import sys
import threading
import time
from typing import Any
import unicodedata
import urllib.parse

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import dag
import render

MAX_POST_BYTES = 1_048_576
# Seconds a client may stall a read; the event stream writes a heartbeat well within it.
HTTP_TIMEOUT = 30
# How far past the known cells an execute may reach before the next sync catches up.
MAX_UNSYNCED_CELLS = 1000
# Seconds an idle kernel gets to list its variables; the command loop waits on it.
INSPECT_TIMEOUT = 10.0
KERNEL_READY_TIMEOUT = 30
# Seconds a finished cell waits for the kernel's execute_reply, which says whether it ran.
EXECUTE_REPLY_WAIT = 0.5
# Seconds a cell's changed outputs wait before Neovim hears of them, so a fast
# stream reaches the editor as a few events rather than one per chunk.
LIVE_OUTPUTS_INTERVAL = 0.1
# Every report carries all of a cell's outputs, so one that holds a lot is reported
# less often, keeping each cell to about this many characters a second.
LIVE_OUTPUTS_CHARS_PER_SECOND = 2_000_000
# A running cell's preview waits this many times its last render between renders,
# so a cell with many outputs keeps rendering to a small share of the time.
PREVIEW_RENDER_SPACING = 4
_SAFE_FILENAME_RE = re.compile(r"[^A-Za-z0-9._-]")

INSPECT_VARS_CODE = r"""
def __ipynb_peek_inspect():
    import json as _j, sys as _s, types as _t
    rows = []
    skip = ("In", "Out", "get_ipython", "exit", "quit", "open")
    for _k, _v in list(globals().items()):
        if _k.startswith("_") or _k in skip:
            continue
        if isinstance(_v, (_t.ModuleType, _t.FunctionType, _t.BuiltinFunctionType, type)):
            continue
        _shape = ""
        if hasattr(_v, "shape"):
            try:
                _shape = str(getattr(_v, "shape"))
            except Exception:
                pass
        elif isinstance(_v, (list, tuple, dict, set, frozenset, str, bytes)):
            _shape = f"len={len(_v)}"
        _size = None
        try:
            if hasattr(_v, "memory_usage"):
                _m = _v.memory_usage(deep=True)
                _size = int(_m.sum() if hasattr(_m, "sum") else _m)
            elif hasattr(_v, "nbytes"):
                _size = int(_v.nbytes)
            else:
                _size = int(_s.getsizeof(_v))
        except Exception:
            pass
        try:
            _prev = repr(_v).replace("\n", " ")[:120]
        except Exception:
            _prev = "<unprintable>"
        rows.append({
            "name": _k, "type": type(_v).__name__, "shape": _shape,
            "size_bytes": _size, "preview": _prev,
        })
    rows.sort(key=lambda r: r["name"])
    print("__IPYNB_PEEK_VARS__" + _j.dumps(rows))
__ipynb_peek_inspect()
del __ipynb_peek_inspect
"""


def _safe_int(val: Any, default: int | None = None) -> int | None:
    if isinstance(val, bool) or val is None:
        return default
    try:
        return int(val)
    except (TypeError, ValueError, OverflowError):
        return default


def _unit(val: Any) -> float | None:
    """A finite number clamped to 0..1, else None."""
    if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val):
        return None
    return round(min(1.0, max(0.0, float(val))), 4)


def _normalize_src(raw: Any) -> str:
    if isinstance(raw, list):
        return "".join(str(x) for x in raw)
    return str(raw) if isinstance(raw, str) else ""


def _outputs_size(outputs: list[dict[str, Any]]) -> int:
    size = 0
    for out in outputs:
        text = out.get("text")
        if isinstance(text, str):
            size += len(text)
        data = out.get("data")
        if isinstance(data, dict):
            size += sum(len(v) for v in data.values() if isinstance(v, str))
    return size


def _settle_line(line: str, partial: bool) -> str:
    """What a terminal shows for one line of stream text."""
    if "\x1b" in line:
        # Escape codes take no columns, so keep whole frames rather than splice them.
        parts = line.split("\r")
        last = next((p for p in reversed(parts[:-1]) if p), "")
        if partial and len(parts) > 1:
            return last + "\r" + parts[-1]
        return parts[-1] or last
    # One entry per terminal cell; "" is the right half of a wide character.
    screen: list[str] = []
    col = 0
    for ch in line:
        if ch == "\r":
            col = 0
        elif ch == "\b":
            col = max(0, col - 1)
        elif col and unicodedata.category(ch) in ("Mn", "Me"):
            start = col - 1
            while start and screen[start] == "":
                start -= 1
            screen[start] += ch
        else:
            width = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
            # A wide character written over in part goes, as in a terminal.
            for cell in range(col, min(col + width, len(screen))):
                start = cell
                while start and screen[start] == "":
                    start -= 1
                end = start + 1
                while end < len(screen) and screen[end] == "":
                    end += 1
                screen[start:end] = [" "] * (end - start)
            screen[col:col + width] = [ch] + [""] * (width - 1)
            col += width
    shown = "".join(screen)
    if partial and col < len(screen):
        if screen[col] == "":
            # The cursor sits inside a wide character; the next chunk replays the raw line.
            return line
        # Writing the start again puts the cursor back for the next chunk.
        return shown + "\r" + "".join(screen[:col])
    return shown


def _append_stream(text: str, chunk: str) -> str:
    """Append a stream chunk, dropping what \\r and \\b overwrote, as Jupyter stores it."""
    start = text.rfind("\n") + 1
    tail = text[start:] + chunk
    if "\r" not in tail and "\b" not in tail:
        return text + chunk
    lines = tail.split("\n")
    settled = [_settle_line(line, False) for line in lines[:-1]]
    settled.append(_settle_line(lines[-1], True))
    return text[:start] + "\n".join(settled)


def _make_cell(
    index: int,
    cell_type: str = "code",
    source: str = "",
    *,
    execution_count: int | None = None,
    outputs: list[dict[str, Any]] | None = None,
    status: str = "idle",
    duration_ms: int | None = None,
    has_error: bool = False,
) -> dict[str, Any]:
    return {
        "index": index,
        "cell_type": cell_type,
        "source": source,
        "execution_count": execution_count,
        "outputs": list(outputs) if (cell_type == "code" and outputs) else [],
        "status": status,
        "duration_ms": duration_ms,
        "has_error": has_error,
    }


def _reconcile_cells(
    old_cells: list[dict[str, Any]],
    live_cells: list[dict[str, Any]],
) -> tuple[list[dict[str, Any]], dict[int, int]]:
    """Two-pass reconciliation matching exact (cell_type, source) then position.

    Returns (new_cells, old_to_new_index_map).
    """
    parsed: list[tuple[str, str]] = [
        (str(c.get("cell_type", "code")), _normalize_src(c.get("source", "")))
        for c in live_cells
    ]
    matched_old: dict[int, int] = {}
    used_old: set[int] = set()

    # Pass 1a: exact (cell_type, source) match at same index
    for new_idx, (ctype, src) in enumerate(parsed):
        if new_idx < len(old_cells):
            prev = old_cells[new_idx]
            if prev["cell_type"] == ctype and prev["source"] == src:
                matched_old[new_idx] = new_idx
                used_old.add(new_idx)

    # Pass 1b: exact (cell_type, source) match at any unused index
    for new_idx, (ctype, src) in enumerate(parsed):
        if new_idx in matched_old:
            continue
        for old_idx, prev in enumerate(old_cells):
            if old_idx not in used_old and prev["cell_type"] == ctype and prev["source"] == src:
                matched_old[new_idx] = old_idx
                used_old.add(old_idx)
                break

    # Pass 2: positional fallback for edited-in-place cells of matching type
    for new_idx, (ctype, _src) in enumerate(parsed):
        if new_idx in matched_old or new_idx >= len(old_cells) or new_idx in used_old:
            continue
        if old_cells[new_idx]["cell_type"] == ctype:
            matched_old[new_idx] = new_idx
            used_old.add(new_idx)

    new_cells: list[dict[str, Any]] = []
    old_to_new: dict[int, int] = {}
    for new_idx, (ctype, src) in enumerate(parsed):
        old_idx = matched_old.get(new_idx)
        if old_idx is not None:
            prev = old_cells[old_idx]
            old_to_new[old_idx] = new_idx
            new_cells.append(
                _make_cell(
                    new_idx,
                    ctype,
                    src,
                    execution_count=prev["execution_count"],
                    outputs=prev["outputs"],
                    status=prev["status"],
                    duration_ms=prev["duration_ms"],
                    has_error=prev["has_error"],
                )
            )
        else:
            new_cells.append(_make_cell(new_idx, ctype, src))

    return new_cells, old_to_new


def _project_root(path: str) -> str:
    """Nearest ancestor holding a .git entry, else path itself. A home folder under git does not count."""
    home = os.path.realpath(os.path.expanduser("~"))
    current = path
    while current != home:
        if os.path.exists(os.path.join(current, ".git")):
            return current
        parent = os.path.dirname(current)
        if parent == current:
            break
        current = parent
    return path


_ASSET_TYPES: dict[str, str] = {
    ".apng": "image/apng", ".avif": "image/avif", ".bmp": "image/bmp",
    ".gif": "image/gif", ".ico": "image/x-icon", ".jpeg": "image/jpeg",
    ".jpg": "image/jpeg", ".png": "image/png", ".svg": "image/svg+xml",
    ".webp": "image/webp",
}


# CSP cannot exclude one port; render keeps the preview's own port out of frames.
_APP_FRAME_SOURCES = " ".join(
    f"{scheme}://{host}:*" for scheme in ("http", "https") for host in ("127.0.0.1", "localhost")
)


def _page_csp(nonce: str, apps: bool = False) -> str:
    frame_src = _APP_FRAME_SOURCES if apps else "'none'"
    return (
        f"default-src 'self'; script-src 'nonce-{nonce}'; style-src 'self' 'unsafe-inline'; "
        "img-src 'self' data: http: https:; connect-src 'self'; object-src 'none'; "
        f"base-uri 'none'; frame-src {frame_src}; form-action 'self'"
    )


def sanitize_filename(name: str) -> str:
    cleaned = _SAFE_FILENAME_RE.sub("_", name).strip("._")
    return cleaned or "notebook"


class _EventMailbox:
    """A preview client's unsent events, keeping only the latest render of each cell.

    A client that stops reading then holds about one render of the notebook, and
    still ends up with the final state when it reads again.
    """

    _LATEST_ONLY = ("full", "cursor")

    def __init__(self) -> None:
        self._pending: dict[Any, tuple[str, str] | None] = {}
        self._cond = threading.Condition()

    def put(self, event: str, data: str, key: Any = None) -> None:
        with self._cond:
            if event == "full":
                # A full render holds every cell.
                self._pending = {
                    k: v for k, v in self._pending.items()
                    if not (isinstance(k, tuple) and k[0] == "cell")
                }
            if key is None:
                key = event if event in self._LATEST_ONLY else object()
            # A newer event of a kind goes after what is already waiting.
            self._pending.pop(key, None)
            self._pending[key] = (event, data)
            self._cond.notify()

    def close(self) -> None:
        with self._cond:
            self._pending[object()] = None
            self._cond.notify()

    def get(self, timeout: float) -> tuple[str, str] | None:
        with self._cond:
            if not self._cond.wait_for(lambda: self._pending, timeout):
                raise queue.Empty
            return self._pending.pop(next(iter(self._pending)))

    def get_nowait(self) -> tuple[str, str] | None:
        return self.get(0)


class NotebookSession:
    """Thread-safe state for the single active notebook preview & kernel."""

    def __init__(self, emit_fn=None) -> None:
        self.lock = threading.RLock()
        self._kernel_start_lock = threading.Lock()
        self.token: str = secrets.token_urlsafe(24)
        self.port: int = 0
        self.title: str = "Notebook"
        self.notebook_dir: str = os.getcwd()
        self.notebook_path: str | None = None
        self.kernel_name: str = "python3"
        self.active_index: int | None = None
        self.preview_html: bool = False
        self.line_sync: bool = False
        self.cursor: dict[str, Any] | None = None
        self.preview_apps: bool = False
        # Report a running cell's outputs to Neovim as they arrive, not only when it ends.
        self.live_outputs: bool = False
        self.theme_css: str = ""

        self.cells: list[dict[str, Any]] = []
        self.analysis: list[dict[str, Any]] = []
        self.exec_state: dict[int, dict[str, Any]] = {}
        self.stale_map: dict[int, dict[str, Any]] = {}
        self.exec_count_to_cell: dict[int, int] = {}

        self._sse_clients: set[_EventMailbox] = set()
        self._sse_lock = threading.Lock()

        self._km: Any = None
        self._kc: Any = None
        self._kernel_stop = threading.Event()
        self._iopub_thread: threading.Thread | None = None
        self._stdin_thread: threading.Thread | None = None
        self._running_msgs: dict[str, dict[str, Any]] = {}
        self._pending_clear: set[int] = set()
        self._display_outputs: dict[str, list[dict[str, Any]]] = {}
        # Rich outputs the running kernel produced, by id(), with a key the page
        # keeps their frames by. Only these may embed local app frames, so a
        # notebook from elsewhere cannot frame local services.
        self._live_outputs: dict[int, tuple[int, dict[str, Any]]] = {}
        self._live_seq = 0
        # Cells whose outputs Neovim has not seen yet, with when to report them.
        self._live_due: dict[int, float] = {}
        # Cells whose preview is out of date, with when to render them, and what the
        # last render took. Renders run outside self.lock; this lock keeps their order.
        self._preview_due: dict[int, float] = {}
        self._preview_cost: dict[int, float] = {}
        self._render_lock = threading.Lock()
        self._clock = time.monotonic
        self._inspect_waiters: dict[str, tuple[threading.Event, list[str]]] = {}
        # The kernel's unanswered input() request, as the prompts get it, and its execute id.
        self._input_request: dict[str, Any] | None = None
        self._input_parent: str | None = None

        self._emit_fn = emit_fn or self._default_emit
        self._stdout_lock = threading.Lock()
        self.shutdown_event = threading.Event()

    def _default_emit(self, obj: dict[str, Any]) -> None:
        line = json.dumps(obj, ensure_ascii=False)
        with self._stdout_lock:
            sys.stdout.write(line + "\n")
            sys.stdout.flush()

    def emit(self, obj: dict[str, Any]) -> None:
        self._emit_fn(obj)

    # --- SSE pub/sub ---

    def add_sse_client(self) -> _EventMailbox:
        q = _EventMailbox()
        with self._sse_lock:
            self._sse_clients.add(q)
        return q

    def remove_sse_client(self, q: _EventMailbox) -> None:
        with self._sse_lock:
            self._sse_clients.discard(q)

    def broadcast_sse(self, event: str, data: str, key: Any = None) -> None:
        with self._sse_lock:
            clients = list(self._sse_clients)
        for q in clients:
            q.put(event, data, key)

    def render_notebook_html(self) -> str:
        with self.lock:
            frags = [
                render.render_cell_html(
                    {**cell, "index": idx},
                    self.stale_map.get(idx),
                    token=self.token,
                    active=(self.active_index == idx),
                    raw_html=self.preview_html,
                    line_sync=self.line_sync,
                    own_port=self.port,
                    app_outputs=self._app_outputs(),
                    tokens=bool(self.theme_css),
                )
                for idx, cell in enumerate(self.cells)
            ]
            return render.theme_style(self.theme_css) + "\n".join(frags)

    def render_page(
        self, *, report: bool = False, export: bool = False, nonce: str = ""
    ) -> str:
        with self.lock:
            return render.render_document(
                self.cells,
                self.stale_map,
                self.title,
                report=report,
                export=export,
                token=self.token,
                active_index=self.active_index,
                nonce=nonce,
                raw_html=self.preview_html,
                line_sync=self.line_sync,
                own_port=self.port,
                app_outputs=self._app_outputs(),
                theme=self.theme_css,
            )

    def _broadcast_full(self) -> None:
        with self._render_lock:
            self.broadcast_sse("full", self.render_notebook_html())

    def _broadcast_cell(self, idx: int) -> None:
        """Render one cell for the preview; never called with self.lock held."""
        with self._render_lock:
            with self.lock:
                if not (0 <= idx < len(self.cells)):
                    return
                cell = {**self.cells[idx], "index": idx}
                cell["outputs"] = list(cell["outputs"])
                stale = self.stale_map.get(idx)
                options = {
                    "token": self.token,
                    "active": self.active_index == idx,
                    "raw_html": self.preview_html,
                    "line_sync": self.line_sync,
                    "own_port": self.port,
                    "app_outputs": self._app_outputs(),
                    "tokens": bool(self.theme_css),
                }
            started = time.monotonic()
            frag = render.render_cell_html(cell, stale, **options)
            self._preview_cost[idx] = time.monotonic() - started
            self.broadcast_sse("cell", json.dumps({"index": idx, "html": frag}), ("cell", idx))

    def _queue_preview(self, idx: int, now: bool = False) -> None:
        if now:
            self._preview_due[idx] = -math.inf
        elif idx not in self._preview_due:
            spacing = PREVIEW_RENDER_SPACING * self._preview_cost.get(idx, 0.0)
            self._preview_due[idx] = self._clock() + max(LIVE_OUTPUTS_INTERVAL, spacing)

    def _flush_preview(self) -> float:
        """Render cells that are due and return the seconds until the next one is."""
        with self.lock:
            now = self._clock()
            due = [i for i, at in self._preview_due.items() if at <= now]
            for idx in due:
                del self._preview_due[idx]
            wait = min(self._preview_due.values(), default=math.inf) - now
        for idx in due:
            self._broadcast_cell(idx)
        return wait

    def _recompute_dag(self) -> set[int]:
        old_stale = dict(self.stale_map)
        self.analysis = dag.analyze(self.cells)
        self.stale_map = dag.compute_stale(self.analysis, self.exec_state)
        all_keys = set(old_stale.keys()) | set(self.stale_map.keys())
        return {k for k in all_keys if old_stale.get(k) != self.stale_map.get(k)}

    def _emit_dag_status(self) -> None:
        with self.lock:
            stale_payload = {str(k): v for k, v in self.stale_map.items()}
        self.emit({"type": "dag_status", "stale": stale_payload})

    def _cell_status_payload(self, idx: int) -> dict[str, Any]:
        c = self.cells[idx]
        return {
            "index": idx,
            "status": c.get("status", "idle"),
            "execution_count": c.get("execution_count"),
            "duration_ms": c.get("duration_ms"),
            "has_error": bool(c.get("has_error", False)),
        }

    def _emit_all_statuses(self, aborted: set[int] = frozenset()) -> None:
        with self.lock:
            items = [self._cell_status_payload(i) for i in range(len(self.cells))]
        for item in items:
            if item["index"] in aborted:
                item["aborted"] = True
        self.emit({"type": "cells_status", "cells": items})

    def _emit_kernel_status(self, starting: bool = False) -> None:
        # Sent under the lock, so reports from two threads arrive in the order of the state.
        with self.lock:
            running = self._km is not None and self._km.is_alive()
            event = {"type": "kernel", "name": self.kernel_name, "running": running}
            if starting:
                event["starting"] = True
            self.emit(event)

    # --- Notebook commands ---

    def _load_render_cells(self, raw_cells: list[Any]) -> None:
        new_cells: list[dict[str, Any]] = []
        new_exec: dict[int, dict[str, Any]] = {}
        self.exec_count_to_cell.clear()

        for idx, raw in enumerate(raw_cells):
            if not isinstance(raw, dict):
                continue
            src = _normalize_src(raw.get("source", ""))
            ctype = str(raw.get("cell_type", "code"))
            outputs = raw.get("outputs") if isinstance(raw.get("outputs"), list) else []
            ec = _safe_int(raw.get("execution_count"))
            has_err = any(
                isinstance(o, dict) and o.get("output_type") == "error" for o in outputs
            )
            new_cells.append(
                _make_cell(idx, ctype, src, execution_count=ec, outputs=outputs, has_error=has_err)
            )
            if ctype == "code" and ec is not None:
                self.exec_count_to_cell[ec] = idx
                prev = self.exec_state.get(idx)
                same_ec = prev is not None and prev.get("execution_count") == ec
                ex_hash = prev.get("executed_hash") if same_ec else dag.hash_source(src)
                new_exec[idx] = {
                    "executed_hash": ex_hash or dag.hash_source(src),
                    "execution_count": ec,
                    "has_error": has_err,
                }

        self.cells = new_cells
        self.exec_state = new_exec
        self._live_outputs = {}
        self._live_due.clear()
        self._preview_due.clear()
        self._recompute_dag()

    def cmd_render(self, msg: dict[str, Any]) -> dict[str, Any]:
        raw_nb = msg.get("notebook")
        nb_cells = msg.get("cells")
        if raw_nb is not None:
            nb = json.loads(raw_nb) if isinstance(raw_nb, str) else raw_nb
            if not isinstance(nb, dict):
                return {"ok": False, "error": "notebook must be a JSON object"}
            nb_cells = nb.get("cells", [])
            meta = nb.get("metadata") if isinstance(nb.get("metadata"), dict) else {}
            ks = meta.get("kernelspec") if isinstance(meta.get("kernelspec"), dict) else {}
            if isinstance(ks.get("name"), str) and ks["name"]:
                self.kernel_name = ks["name"]
        if isinstance(msg.get("kernel_name"), str) and msg["kernel_name"]:
            self.kernel_name = msg["kernel_name"]
        if not isinstance(nb_cells, list):
            return {"ok": False, "error": "cells must be a list"}

        path = msg.get("path")
        nb_dir = msg.get("dir")
        with self.lock:
            if isinstance(path, str) and path:
                self.notebook_path = path
                self.title = os.path.basename(path)
                nb_dir = nb_dir or os.path.dirname(path)
            if isinstance(nb_dir, str) and nb_dir:
                self.notebook_dir = os.path.abspath(nb_dir)
            self._load_render_cells(nb_cells)

        self._emit_kernel_status()
        self._emit_all_statuses()
        self._emit_dag_status()
        self._broadcast_full()
        return {"ok": True}

    def cmd_sync(self, msg: dict[str, Any]) -> dict[str, Any]:
        live_cells = msg.get("cells")
        if not isinstance(live_cells, list):
            return {"ok": False, "error": "cells must be a list"}
        valid_cells = [c for c in live_cells if isinstance(c, dict)]

        with self.lock:
            new_cells, old_to_new = _reconcile_cells(self.cells, valid_cells)
            new_exec = {
                old_to_new[old_idx]: state
                for old_idx, state in self.exec_state.items()
                if old_idx in old_to_new
            }
            self.cells = new_cells
            self.exec_state = new_exec
            self.exec_count_to_cell = {
                int(c["execution_count"]): idx
                for idx, c in enumerate(new_cells)
                if c.get("execution_count") is not None
            }
            self._remap_running_indices(old_to_new)
            self._recompute_dag()

        self._emit_dag_status()
        self._emit_all_statuses()
        self._broadcast_full()
        return {"ok": True}

    def _remap_running_indices(self, old_to_new: dict[int, int]) -> None:
        remapped_msgs: dict[str, dict[str, Any]] = {}
        for mid, info in self._running_msgs.items():
            old_idx = info["index"]
            if old_idx in old_to_new:
                info["index"] = old_to_new[old_idx]
                remapped_msgs[mid] = info
        self._running_msgs = remapped_msgs
        self._pending_clear = {old_to_new[i] for i in self._pending_clear if i in old_to_new}
        self._live_due = {
            old_to_new[i]: due for i, due in self._live_due.items() if i in old_to_new
        }
        self._preview_due = {
            old_to_new[i]: due for i, due in self._preview_due.items() if i in old_to_new
        }

    def cmd_cursor(self, msg: dict[str, Any]) -> dict[str, Any]:
        idx = _safe_int(msg.get("index"))
        if idx is not None:
            payload: dict[str, Any] = {"index": idx}
            line = _safe_int(msg.get("line"))
            ratio = _unit(msg.get("ratio"))
            echo = None
            if self.line_sync and line is not None and line >= 0 and ratio is not None:
                # line 0 is the cell marker, `lines` the body length and `ratio`
                # the cursor row as a fraction of the editor window height
                payload["line"] = line
                payload["lines"] = max(line, _safe_int(msg.get("lines")) or 0)
                payload["ratio"] = ratio
                if msg.get("follow") is True:
                    payload["follow"] = True
                if msg.get("from") in ("preview", "click"):
                    # the editor followed the page: the page marks the line, but stays put
                    echo = {**payload, "from": msg["from"]}
            with self.lock:
                self.active_index = idx
                self.cursor = payload
            self.broadcast_sse("cursor", json.dumps(echo or payload))
        return {"ok": True}

    def cmd_theme(self, msg: dict[str, Any]) -> dict[str, Any]:
        with self.lock:
            self.theme_css = render.theme_css(msg)
        self._broadcast_full()
        return {"ok": True}

    def cmd_dag_query(self, msg: dict[str, Any]) -> dict[str, Any]:
        kind = msg.get("kind")
        idx = _safe_int(msg.get("index"))
        with self.lock:
            if kind == "affected":
                if idx is None:
                    return {"ok": False, "error": "index required"}
                return {"ok": True, "indices": dag.affected_slice(self.analysis, idx)}
            if kind == "upstream":
                if idx is None:
                    return {"ok": False, "error": "index required"}
                return {"ok": True, "indices": dag.upstream_slice(self.analysis, idx)}
            if kind == "deps":
                if idx is None or not (0 <= idx < len(self.analysis)):
                    return {"ok": False, "error": "invalid cell index"}
                entry = self.analysis[idx]
                return {
                    "ok": True,
                    "index": idx,
                    "defs": entry["defs"],
                    "reads": entry["reads"],
                    "mutations": entry["mutations"],
                    "upstream": {str(k): v for k, v in entry["upstream"].items()},
                    "downstream": {str(k): v for k, v in entry["downstream"].items()},
                    "late_defs": entry["late_defs"],
                    "redefinitions": entry["redefinitions"],
                    "stale": self.stale_map.get(idx),
                }
            if kind == "audit":
                return {"ok": True, "issues": dag.audit(self.analysis, self.exec_state)}
        return {"ok": False, "error": f"unknown dag_query kind: {kind}"}

    def cmd_export(self, msg: dict[str, Any]) -> dict[str, Any]:
        report = msg.get("mode", "html") == "report"
        out_path = msg.get("path")
        if not isinstance(out_path, str) or not out_path:
            if self.notebook_path:
                stem, _ = os.path.splitext(self.notebook_path)
                out_path = stem + (".report.html" if report else ".html")
            else:
                out_path = os.path.join(self.notebook_dir, "notebook.html")
        html_doc = self.render_page(report=report, export=True)
        with open(out_path, "w", encoding="utf-8") as fh:
            fh.write(html_doc)
        return {"ok": True, "path": out_path}

    def cmd_print(self, _msg: dict[str, Any]) -> dict[str, Any]:
        self.broadcast_sse("print", "{}")
        return {"ok": True}

    # --- Kernel lifecycle ---

    def _ensure_kernel(self) -> None:
        with self.lock:
            if self._km is not None and self._km.is_alive() and self._kc is not None:
                return

        with self._kernel_start_lock:
            with self.lock:
                if self._km is not None and self._km.is_alive() and self._kc is not None:
                    return
                kernel_name = self.kernel_name
                notebook_dir = self.notebook_dir

            try:
                from jupyter_client import KernelManager
            except ImportError as exc:
                raise RuntimeError(
                    "jupyter_client is not installed in this Python environment"
                ) from exc

            self._emit_kernel_status(starting=True)
            km = KernelManager(kernel_name=kernel_name)
            kc = None
            try:
                km.start_kernel(cwd=notebook_dir)
                kc = km.client()
                kc.start_channels()
                kc.wait_for_ready(timeout=KERNEL_READY_TIMEOUT)
            except BaseException:
                # SIGTERM arrives here as SystemExit too; nothing else can stop this kernel yet.
                if kc is not None:
                    try:
                        kc.stop_channels()
                    except Exception:
                        pass
                try:
                    km.shutdown_kernel(now=True)
                except Exception:
                    pass
                self._emit_kernel_status()
                raise

            with self.lock:
                self._km = km
                self._kc = kc
                # Each kernel's threads keep their own client and stop event, so a
                # stopped kernel's loop never reads or reports on the next one.
                stop = self._kernel_stop = threading.Event()
                self._iopub_thread = threading.Thread(
                    target=self._iopub_loop, args=(kc, km, stop), name="ipynb-iopub", daemon=True
                )
                self._stdin_thread = threading.Thread(
                    target=self._stdin_loop, args=(kc, stop), name="ipynb-stdin", daemon=True
                )
                self._iopub_thread.start()
                self._stdin_thread.start()
        self._emit_kernel_status()

    def _stop_kernel(self) -> set[int]:
        """Stops the kernel and returns the cells whose runs it cut or dropped."""
        with self.lock:
            self._kernel_stop.set()
            kc, km = self._kc, self._km
            self._kc = self._km = None
            stopped = set()
            for info in self._running_msgs.values():
                idx = info["index"]
                if not (0 <= idx < len(self.cells)):
                    continue
                stopped.add(idx)
                cell = self.cells[idx]
                cell["status"] = "idle"
                if info.get("started"):
                    # The run did not finish: its count goes, its outputs so far stay.
                    cell["execution_count"] = None
                    cell["duration_ms"] = None
                    self._live_due.setdefault(idx, 0.0)
            self._running_msgs.clear()
            self._pending_clear.clear()
            self._close_input_request()
            # No idle event follows, so what Neovim has not seen yet goes out now.
            self._report_live_outputs(list(self._live_due))
            self._display_outputs.clear()
            waiters = list(self._inspect_waiters.values())
            self._inspect_waiters.clear()
        for evt, _chunks in waiters:
            evt.set()
        if kc is not None:
            try:
                kc.stop_channels()
            except Exception:
                pass
        if km is not None:
            try:
                km.shutdown_kernel(now=True)
            except Exception:
                pass
        self._emit_kernel_status()
        return stopped

    def _handle_kernel_death(self, km_seen: Any = None) -> None:
        """Fail all in-flight executions if the kernel crashes/OOMs mid-run.

        `km_seen` is the kernel the reporting loop watched; another one is left alone.
        """
        with self.lock:
            if km_seen is not None and self._km is not km_seen:
                return
            running = list(self._running_msgs.values())
            self._running_msgs.clear()
            self._pending_clear.clear()
            self._close_input_request()
            # Running cells get their final report with the KernelDied error below.
            dying = {info["index"] for info in running}
            self._report_live_outputs([i for i in self._live_due if i not in dying])
            self._live_due.clear()
            # The loop that renders these is ending.
            pending = [i for i in self._preview_due if i not in dying]
            self._preview_due.clear()
            self._display_outputs.clear()
            waiters = list(self._inspect_waiters.values())
            self._inspect_waiters.clear()
            kc, km = self._kc, self._km
            self._kc = self._km = None
            errored_indices: list[int] = []
            for info in running:
                idx = info["index"]
                if not (0 <= idx < len(self.cells)):
                    continue
                cell = self.cells[idx]
                cell["status"] = "idle"
                cell["has_error"] = True
                cell["outputs"].append(
                    {
                        "output_type": "error",
                        "ename": "KernelDied",
                        "evalue": "Jupyter kernel exited unexpectedly",
                        "traceback": ["KernelDied: Jupyter kernel exited unexpectedly"],
                    }
                )
                errored_indices.append(idx)

        for evt, _chunks in waiters:
            evt.set()
        if kc is not None:
            try:
                kc.stop_channels()
            except Exception:
                pass
        # Kills what the kernel left in its process group and removes its connection file.
        if km is not None:
            try:
                km.shutdown_kernel(now=True)
            except Exception:
                pass

        for idx in errored_indices:
            with self.lock:
                cell = self.cells[idx]
                outputs_copy = list(cell["outputs"])
                ec = cell.get("execution_count")
                status_payload = self._cell_status_payload(idx)
            self.emit(
                {
                    "type": "cell_outputs",
                    "index": idx,
                    "execution_count": ec,
                    "outputs": outputs_copy,
                }
            )
            self.emit({"type": "cell_status", **status_payload})
            self._broadcast_cell(idx)
        for idx in pending:
            self._broadcast_cell(idx)
        self._emit_kernel_status()

    def _iopub_loop(self, kc: Any, km: Any, stop: threading.Event) -> None:
        while not stop.is_set():
            due_in = min(self._flush_live_outputs(), self._flush_preview())
            try:
                msg = kc.get_iopub_msg(timeout=min(0.25, due_in))
            except queue.Empty:
                if stop.is_set():
                    break
                if not km.is_alive():
                    self._handle_kernel_death(km)
                    break
                continue
            except Exception:
                if stop.is_set():
                    break
                if not km.is_alive():
                    self._handle_kernel_death(km)
                    break
                time.sleep(0.05)
                continue
            if stop.is_set():
                break
            self._await_execute_reply(kc, msg)
            self._handle_iopub_msg(msg)

    def _await_execute_reply(self, kc: Any, msg: dict[str, Any]) -> None:
        """Reads shell replies, for a short while, until the run this idle status ends has its own.

        Only here is the shell socket read, under self.lock, as every execute sends on it.
        """
        content = msg.get("content") or {}
        if msg.get("msg_type") != "status" or content.get("execution_state") != "idle":
            return
        parent_id = (msg.get("parent_header") or {}).get("msg_id")
        deadline = time.monotonic() + EXECUTE_REPLY_WAIT
        while True:
            with self.lock:
                run_info = self._running_msgs.get(parent_id)
                if run_info is None or self._kc is not kc:
                    return
                while True:
                    try:
                        reply = kc.get_shell_msg(timeout=0)
                    except queue.Empty:
                        break
                    except Exception:
                        return
                    if reply.get("msg_type") == "execute_reply":
                        answered = (reply.get("parent_header") or {}).get("msg_id")
                        info = self._running_msgs.get(answered)
                        if info is not None:
                            info["reply"] = reply.get("content") or {}
                if "reply" in run_info:
                    return
            if time.monotonic() >= deadline:
                return
            time.sleep(0.01)

    def _stdin_loop(self, kc: Any, stop: threading.Event) -> None:
        while not stop.is_set():
            try:
                msg = kc.get_stdin_msg(timeout=0.25)
            except queue.Empty:
                continue
            except Exception:
                if stop.is_set():
                    break
                time.sleep(0.05)
                continue
            self._handle_stdin_msg(msg)

    def _handle_stdin_msg(self, msg: dict[str, Any]) -> None:
        if msg.get("msg_type") != "input_request":
            return
        content = msg.get("content") or {}
        request = {
            "request": str((msg.get("header") or {}).get("msg_id", "")),
            "prompt": str(content.get("prompt", "")),
            "password": bool(content.get("password", False)),
        }
        with self.lock:
            self._input_request = request
            self._input_parent = (msg.get("parent_header") or {}).get("msg_id")
            self.emit({"type": "input_request", **request})
            self.broadcast_sse("stdin", json.dumps(request))

    def _close_input_request(self, parent: str | None = None) -> None:
        """Drops the open input request (only `parent`'s, when given) and closes its prompts."""
        request = self._input_request
        if request is None or (parent is not None and parent != self._input_parent):
            return
        self._input_request = self._input_parent = None
        self.emit({"type": "input_done", "request": request["request"]})
        self.broadcast_sse("stdin", json.dumps({"request": request["request"], "done": True}))

    def _flush_pending_clear(self, idx: int) -> None:
        if idx in self._pending_clear:
            self.cells[idx]["outputs"] = []
            self._pending_clear.discard(idx)

    def _emit_cell_outputs(self, idx: int) -> None:
        cell = self.cells[idx]
        self.emit(
            {
                "type": "cell_outputs",
                "index": idx,
                "execution_count": cell.get("execution_count"),
                "outputs": list(cell["outputs"]),
            }
        )

    def _queue_live_outputs(self, idx: int) -> None:
        # The first change since the last report sets the time, so a burst coalesces.
        if not self.live_outputs or idx in self._live_due:
            return
        size = _outputs_size(self.cells[idx]["outputs"])
        delay = max(LIVE_OUTPUTS_INTERVAL, size / LIVE_OUTPUTS_CHARS_PER_SECOND)
        self._live_due[idx] = self._clock() + delay

    def _report_live_outputs(self, indices: list[int]) -> None:
        for idx in indices:
            del self._live_due[idx]
            if 0 <= idx < len(self.cells):
                self._emit_cell_outputs(idx)

    def _flush_live_outputs(self) -> float:
        """Report cells that are due and return the seconds until the next one is."""
        if not self._live_due:
            return math.inf
        with self.lock:
            now = self._clock()
            self._report_live_outputs([i for i, due in self._live_due.items() if due <= now])
            return min(self._live_due.values(), default=math.inf) - now

    def _on_iopub_status(
        self, parent_id: str, run_info: dict[str, Any], content: dict[str, Any]
    ) -> None:
        idx = run_info["index"]
        cell = self.cells[idx]
        state = content.get("execution_state")
        if state == "busy":
            # Time the cell from when the kernel starts it, not from when it was queued.
            run_info["start_time"] = time.monotonic()
            cell["status"] = "busy"
            self.emit({"type": "cell_status", **self._cell_status_payload(idx)})
            self._queue_preview(idx, now=True)
            return
        if state != "idle":
            return

        cell["status"] = "idle"
        self._running_msgs.pop(parent_id, None)
        self._pending_clear.discard(idx)
        self._close_input_request(parent_id)
        self._live_due.pop(idx, None)
        started = run_info.get("started")
        reply = run_info.get("reply") or {}
        status = reply.get("status")
        if status in ("ok", "error"):
            aborted = False
            if not started:
                # A kernel that publishes no execute_input ran a silent cell all the same.
                cell["outputs"] = []
                cell["has_error"] = False
            ec = _safe_int(reply.get("execution_count"))
            if ec is not None or not started:
                cell["execution_count"] = ec
            if status == "error":
                cell["has_error"] = True
        elif status == "aborted":
            aborted = True
        else:
            # Without a reply: a request aborted behind an error or interrupt goes busy and
            # idle with nothing between, and an interrupt outside the cell's code (as while
            # the kernel takes the request) ends it with no error: the code did not run.
            aborted = not started or bool(run_info.get("interrupted") and not cell.get("has_error"))
        if aborted and started:
            # The cell gave up its outputs for this run; no count of its own either.
            ec = cell.get("execution_count")
            cell["execution_count"] = None
            if ec is not None and self.exec_count_to_cell.get(int(ec)) == idx:
                del self.exec_count_to_cell[int(ec)]
        if not aborted:
            cell["duration_ms"] = int((time.monotonic() - run_info["start_time"]) * 1000)
            ec = cell.get("execution_count")
            if ec is not None:
                self.exec_count_to_cell[int(ec)] = idx
            self.exec_state[idx] = {
                "executed_hash": run_info["code_hash"],
                "execution_count": ec,
                "has_error": bool(cell.get("has_error", False)),
            }
        changed_stale = self._recompute_dag()
        status_payload = self._cell_status_payload(idx)
        if aborted:
            status_payload["aborted"] = True
        # Display handles it updated in other cells are done changing as well.
        running = {info["index"] for info in self._running_msgs.values()}
        self._report_live_outputs([i for i in self._live_due if i not in running])
        self._emit_cell_outputs(idx)
        self.emit({"type": "cell_status", **status_payload})
        self._emit_dag_status()
        for cidx in changed_stale | {idx}:
            self._queue_preview(cidx, now=True)

    def _on_iopub_stream(self, idx: int, content: dict[str, Any]) -> None:
        self._flush_pending_clear(idx)
        name = content.get("name", "stdout")
        text = str(content.get("text", ""))
        outputs = self.cells[idx]["outputs"]
        same_stream = (
            bool(outputs)
            and outputs[-1].get("output_type") == "stream"
            and outputs[-1].get("name") == name
        )
        if same_stream:
            outputs[-1]["text"] = _append_stream(outputs[-1]["text"], text)
        else:
            outputs.append({"output_type": "stream", "name": name, "text": _append_stream("", text)})
        self._queue_live_outputs(idx)
        self._queue_preview(idx)

    def _on_iopub_rich(self, idx: int, msg_type: str, content: dict[str, Any]) -> None:
        self._flush_pending_clear(idx)
        entry: dict[str, Any] = {
            "output_type": msg_type,
            "data": content.get("data") or {},
            "metadata": content.get("metadata") or {},
        }
        if msg_type == "execute_result":
            entry["execution_count"] = content.get("execution_count")
        self.cells[idx]["outputs"].append(entry)
        if self.preview_apps:
            self._track_live_output(entry)
        display_id = (content.get("transient") or {}).get("display_id")
        if isinstance(display_id, str):
            self._track_display_output(display_id, entry)
        self._queue_live_outputs(idx)
        self._queue_preview(idx)

    def _track_live_output(self, entry: dict[str, Any]) -> None:
        attached = {id(out) for cell in self.cells for out in cell["outputs"]}
        live = {oid: kept for oid, kept in self._live_outputs.items() if oid in attached}
        self._live_seq += 1
        live[id(entry)] = (self._live_seq, entry)
        self._live_outputs = live

    def _app_outputs(self) -> dict[int, int] | None:
        if not self.preview_apps:
            return None
        return {oid: seq for oid, (seq, _out) in self._live_outputs.items()}

    def _track_display_output(self, display_id: str, entry: dict[str, Any]) -> None:
        """Track an output by display_id; forget ones no cell holds so re-runs do not pile up."""
        attached = {id(out) for cell in self.cells for out in cell["outputs"]}
        tracked: dict[str, list[dict[str, Any]]] = {}
        for known_id, outs in self._display_outputs.items():
            kept = [out for out in outs if id(out) in attached]
            if kept:
                tracked[known_id] = kept
        tracked.setdefault(display_id, []).append(entry)
        self._display_outputs = tracked

    def _on_iopub_update_display(self, content: dict[str, Any], running_idx: int | None) -> None:
        display_id = (content.get("transient") or {}).get("display_id")
        if not isinstance(display_id, str):
            return
        targets = {id(out) for out in self._display_outputs.get(display_id, ())}
        if not targets:
            return
        for idx, cell in enumerate(self.cells):
            hits = [out for out in cell["outputs"] if id(out) in targets]
            if not hits:
                continue
            for out in hits:
                out["data"] = content.get("data") or {}
                out["metadata"] = content.get("metadata") or {}
            if self.live_outputs:
                self._queue_live_outputs(idx)
            elif idx != running_idx:
                # The running cell reports its outputs once it goes idle.
                self._emit_cell_outputs(idx)
            self._queue_preview(idx)

    def _on_iopub_error(self, idx: int, content: dict[str, Any]) -> None:
        self._flush_pending_clear(idx)
        self.cells[idx]["has_error"] = True
        self.cells[idx]["outputs"].append(
            {
                "output_type": "error",
                "ename": content.get("ename", "Error"),
                "evalue": content.get("evalue", ""),
                "traceback": content.get("traceback") or [],
            }
        )
        self._queue_live_outputs(idx)
        self._queue_preview(idx)

    def _handle_iopub_msg(self, msg: dict[str, Any]) -> None:
        parent_id = (msg.get("parent_header") or {}).get("msg_id")
        if not parent_id:
            return
        msg_type = msg.get("msg_type", "")
        content = msg.get("content") or {}

        with self.lock:
            inspect_entry = self._inspect_waiters.get(parent_id)
        if inspect_entry is not None:
            evt, chunks = inspect_entry
            if msg_type == "stream" and content.get("name") == "stdout":
                chunks.append(str(content.get("text", "")))
            elif msg_type == "status" and content.get("execution_state") == "idle":
                evt.set()
            return

        with self.lock:
            run_info = self._running_msgs.get(parent_id)
            if msg_type == "update_display_data":
                # Targets are found by display_id, so a finished parent cell is fine.
                self._on_iopub_update_display(content, run_info["index"] if run_info else None)
                return
            if run_info is None:
                return
            idx = run_info["index"]
            if not (0 <= idx < len(self.cells)):
                return
            if msg_type in ("execute_input", "clear_output", "stream", "execute_result",
                            "display_data", "error") and not run_info.get("started"):
                # The kernel took the request: last run's outputs make way for this one's.
                run_info["started"] = True
                cell = self.cells[idx]
                cell["has_error"] = False
                cell["outputs"] = []
                cell["duration_ms"] = None
                self._queue_live_outputs(idx)
            if msg_type == "status":
                self._on_iopub_status(parent_id, run_info, content)
            elif msg_type == "execute_input":
                ec = _safe_int(content.get("execution_count"))
                if ec is not None:
                    self.cells[idx]["execution_count"] = ec
                    self.exec_count_to_cell[ec] = idx
                    self._queue_live_outputs(idx)
                self._queue_preview(idx, now=True)
            elif msg_type == "clear_output":
                if content.get("wait"):
                    self._pending_clear.add(idx)
                else:
                    self.cells[idx]["outputs"] = []
                    self._queue_live_outputs(idx)
                    self._queue_preview(idx)
            elif msg_type == "stream":
                self._on_iopub_stream(idx, content)
            elif msg_type in ("execute_result", "display_data"):
                self._on_iopub_rich(idx, msg_type, content)
            elif msg_type == "error":
                self._on_iopub_error(idx, content)

    def cmd_execute(self, msg: dict[str, Any]) -> dict[str, Any]:
        idx = _safe_int(msg.get("index"))
        if idx is None or idx < 0:
            return {"ok": False, "error": "index must be a non-negative integer"}
        with self.lock:
            known = len(self.cells)
        if idx > known + MAX_UNSYNCED_CELLS:
            return {"ok": False, "error": f"cell index {idx} is out of range"}
        code = _normalize_src(msg.get("code", ""))
        try:
            self._ensure_kernel()
        except Exception as exc:
            return {"ok": False, "error": str(exc)}

        with self.lock:
            while len(self.cells) <= idx:
                self.cells.append(_make_cell(len(self.cells)))
            self.cells[idx]["source"] = code
            self.cells[idx]["status"] = "busy"
            msg_id = self._kc.execute(code, allow_stdin=True)
            self._running_msgs[msg_id] = {
                "index": idx,
                "code_hash": dag.hash_source(code),
                "start_time": time.monotonic(),
            }
            status_payload = self._cell_status_payload(idx)
        self.emit({"type": "cell_status", **status_payload})
        self._broadcast_cell(idx)
        return {"ok": True}

    def cmd_interrupt(self, _msg: dict[str, Any]) -> dict[str, Any]:
        with self.lock:
            km = self._km
            for info in self._running_msgs.values():
                info["interrupted"] = True
        if km is None or not km.is_alive():
            return {"ok": False, "error": "kernel is not running"}
        try:
            km.interrupt_kernel()
            return {"ok": True}
        except Exception as exc:
            return {"ok": False, "error": str(exc)}

    def cmd_restart(self, _msg: dict[str, Any]) -> dict[str, Any]:
        stopped = self._stop_kernel()
        with self.lock:
            self.exec_state.clear()
            self.exec_count_to_cell.clear()
            for cell in self.cells:
                cell["status"] = "idle"
                cell["execution_count"] = None
                cell["duration_ms"] = None
                cell["has_error"] = False
            self._recompute_dag()
        self._emit_all_statuses(aborted=stopped)
        self._emit_dag_status()
        self._broadcast_full()
        reply: dict[str, Any] = {"ok": True, "stopped": sorted(stopped)}
        # As in Jupyter, a restart leaves a new kernel up and idle.
        try:
            self._ensure_kernel()
            reply["started"] = True
        except Exception as exc:
            reply["started"] = False
            reply["error"] = str(exc)
        return reply

    def cmd_kernels(self, _msg: dict[str, Any]) -> dict[str, Any]:
        try:
            from jupyter_client.kernelspec import KernelSpecManager

            specs = KernelSpecManager().get_all_specs()
            kernels = [
                {"name": name, "display_name": (info.get("spec") or {}).get("display_name", name)}
                for name, info in sorted(specs.items())
            ]
            return {"ok": True, "current": self.kernel_name, "kernels": kernels}
        except Exception as exc:
            return {"ok": False, "error": str(exc)}

    def cmd_select_kernel(self, msg: dict[str, Any]) -> dict[str, Any]:
        name = msg.get("name")
        if not isinstance(name, str) or not name:
            return {"ok": False, "error": "kernel name required"}
        with self.lock:
            self.kernel_name = name
        self.cmd_restart({})
        return {"ok": True, "name": name}

    def cmd_input(self, msg: dict[str, Any]) -> dict[str, Any]:
        """Answers the open input request once, from Neovim or the preview.

        An answer naming another request or none, or coming after the first, is dropped.
        """
        value = msg.get("value")
        with self.lock:
            kc = self._kc
            if kc is None:
                return {"ok": False, "error": "kernel is not running"}
            request = self._input_request
            named = msg.get("request")
            if request is None or (request["request"] and named != request["request"]):
                return {"ok": False, "error": "no input request is open"}
            self._close_input_request()
        try:
            kc.input(value if isinstance(value, str) else "")
            return {"ok": True}
        except Exception as exc:
            return {"ok": False, "error": str(exc)}

    def cmd_variables(self, _msg: dict[str, Any]) -> dict[str, Any]:
        evt = threading.Event()
        chunks: list[str] = []
        with self.lock:
            if self._km is None or not self._km.is_alive() or self._kc is None:
                return {"ok": True, "variables": []}
            # It would queue behind the cell, and every command behind it.
            if self._running_msgs:
                return {
                    "ok": False,
                    "error": "the kernel is busy running a cell; try again when it finishes",
                }
            # Execute + register waiter atomically under self.lock so _iopub_loop
            # can never miss a fast reply; silent=True avoids bumping In[N].
            msg_id = self._kc.execute(
                INSPECT_VARS_CODE, silent=True, store_history=False, allow_stdin=False
            )
            self._inspect_waiters[msg_id] = (evt, chunks)
        try:
            answered = evt.wait(timeout=INSPECT_TIMEOUT)
        finally:
            with self.lock:
                self._inspect_waiters.pop(msg_id, None)
        if not answered:
            return {"ok": False, "error": f"the kernel did not answer within {INSPECT_TIMEOUT:g} s"}

        output = "".join(chunks)
        marker = "__IPYNB_PEEK_VARS__"
        pos = output.rfind(marker)
        if pos == -1:
            return {"ok": False, "error": "the kernel did not report its variables"}
        try:
            rows = json.loads(output[pos + len(marker) :].splitlines()[0])
            return {"ok": True, "variables": rows}
        except Exception as exc:
            return {"ok": False, "error": str(exc)}

    def _resolve_jump_cell(self, payload: dict[str, Any]) -> int | None:
        cell_idx = _safe_int(payload.get("cell"))
        if cell_idx is not None:
            return cell_idx
        ec = _safe_int(payload.get("exec_count"))
        with self.lock:
            if ec is not None and ec in self.exec_count_to_cell:
                return self.exec_count_to_cell[ec]
        return _safe_int(payload.get("own_index"))

    def _preview_line(self, source: str, payload: dict[str, Any]) -> dict[str, Any]:
        """The page asks the editor to show a source line at `ratio` of its window height.

        `line` is the offset from the cell marker. With `tail` the target lies that far
        into the cell's lines from `line` on (the stretch below its last anchor).
        A "focus" (double click) also asks the editor to take focus there.
        """
        idx = _safe_int(payload.get("index"))
        line = _safe_int(payload.get("line"))
        ratio = _unit(payload.get("ratio"))
        if idx is None or idx < 0 or line is None or line < 0 or ratio is None:
            return {"ok": False, "error": "invalid line position"}
        event: dict[str, Any] = {
            "type": "preview_line", "source": source, "index": idx, "line": line, "ratio": ratio
        }
        tail = _unit(payload.get("tail"))
        if tail is not None:
            event["tail"] = tail
        self.emit(event)
        return {"ok": True}

    def handle_browser_action(self, payload: dict[str, Any]) -> dict[str, Any]:
        if not isinstance(payload, dict):
            return {"ok": False, "error": "payload must be an object"}
        action = payload.get("action")
        if action == "interrupt":
            return self.cmd_interrupt({})
        if action == "stdin":
            answer = {"value": payload.get("value"), "request": payload.get("request")}
            return self.cmd_input(answer)
        if self.line_sync and action in ("scroll", "click", "focus"):
            return self._preview_line(action, payload)
        if action != "jump":
            return {"ok": False, "error": f"unknown action: {action}"}

        line = max(1, _safe_int(payload.get("line"), 1) or 1)
        kind = payload.get("kind")
        if kind == "file" and isinstance(payload.get("path"), str) and payload["path"]:
            self.emit({"type": "open_file", "path": payload["path"], "line": line})
            return {"ok": True}
        if kind == "cell":
            cell_idx = self._resolve_jump_cell(payload)
            if cell_idx is not None:
                self.emit({"type": "jump_cell_line", "cell_index": cell_idx, "line_offset": line})
            return {"ok": True}
        return {"ok": False, "error": f"invalid jump kind: {kind}"}

    def dispatch(self, msg: dict[str, Any]) -> dict[str, Any]:
        if not isinstance(msg, dict):
            return {"ok": False, "error": "command must be a JSON object"}
        cmd = msg.get("type", "")
        handlers = {
            "render": self.cmd_render,
            "sync": self.cmd_sync,
            "execute": self.cmd_execute,
            "dag_query": self.cmd_dag_query,
            "interrupt": self.cmd_interrupt,
            "restart": self.cmd_restart,
            "kernels": self.cmd_kernels,
            "select_kernel": self.cmd_select_kernel,
            "variables": self.cmd_variables,
            "input": self.cmd_input,
            "cursor": self.cmd_cursor,
            "theme": self.cmd_theme,
            "export": self.cmd_export,
            "print": self.cmd_print,
        }
        fn = handlers.get(cmd) if isinstance(cmd, str) else None
        if fn is None:
            return {"ok": False, "error": f"unknown command: {cmd}"}
        try:
            return fn(msg)
        except Exception as exc:
            return {"ok": False, "error": str(exc)}

    def close(self) -> None:
        self.shutdown_event.set()
        self.broadcast_sse("shutdown", "{}")
        with self._sse_lock:
            for q in list(self._sse_clients):
                q.close()
        self._stop_kernel()


def make_handler(session: NotebookSession):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        timeout = HTTP_TIMEOUT

        def log_message(self, format: str, *args: Any) -> None:
            return

        def _send_bytes(
            self,
            status: int,
            body: bytes,
            content_type: str,
            extra_headers: dict[str, str] | None = None,
        ) -> None:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")
            for k, v in (extra_headers or {}).items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(body)
            self.close_connection = True

        def _authorize(
            self, *, require_origin: bool = False
        ) -> tuple[urllib.parse.SplitResult, dict[str, list[str]]] | None:
            allowed_hosts = {f"127.0.0.1:{session.port}", f"localhost:{session.port}"}
            if self.headers.get("Host", "") not in allowed_hosts:
                self._send_bytes(403, b"Forbidden host", "text/plain; charset=utf-8")
                return None
            parsed = urllib.parse.urlsplit(self.path)
            query = urllib.parse.parse_qs(parsed.query)
            vals = query.get("token")
            if not vals or not secrets.compare_digest(vals[0], session.token):
                self._send_bytes(403, b"Forbidden token", "text/plain; charset=utf-8")
                return None
            if require_origin:
                allowed_origins = {
                    f"http://127.0.0.1:{session.port}",
                    f"http://localhost:{session.port}",
                }
                if self.headers.get("Origin", "") not in allowed_origins:
                    self._send_bytes(403, b"Forbidden origin", "text/plain; charset=utf-8")
                    return None
            return parsed, query

        def _serve_export(self, query: dict[str, list[str]]) -> None:
            is_report = (query.get("report") or ["0"])[0] in ("1", "true")
            body = session.render_page(report=is_report, export=True).encode("utf-8")
            stem = sanitize_filename(os.path.splitext(session.title)[0])
            fname = f"{stem}{'.report' if is_report else ''}.html"
            self._send_bytes(
                200,
                body,
                "text/html; charset=utf-8",
                {"Content-Disposition": f'attachment; filename="{fname}"'},
            )

        def _serve_asset(self, query: dict[str, list[str]]) -> None:
            rel = (query.get("path") or [""])[0]
            if not rel:
                self._send_bytes(400, b"Missing path", "text/plain; charset=utf-8")
                return
            if "\x00" in rel:
                self._send_bytes(400, b"Invalid path", "text/plain; charset=utf-8")
                return
            nb_dir = os.path.realpath(session.notebook_dir)
            candidate = os.path.realpath(os.path.join(nb_dir, rel))
            ctype = _ASSET_TYPES.get(os.path.splitext(candidate)[1].lower())
            if ctype is None:
                self._send_bytes(403, b"Forbidden type", "text/plain; charset=utf-8")
                return
            # Raw HTML in markdown often points at shared images such as ../assets.
            root = _project_root(nb_dir) if session.preview_html else nb_dir
            try:
                common = os.path.commonpath([root, candidate])
            except ValueError:
                self._send_bytes(403, b"Forbidden path", "text/plain; charset=utf-8")
                return
            if common != root or candidate == root:
                self._send_bytes(403, b"Forbidden path", "text/plain; charset=utf-8")
                return
            if not os.path.isfile(candidate):
                self._send_bytes(404, b"Not found", "text/plain; charset=utf-8")
                return
            with open(candidate, "rb") as fh:
                data = fh.read()
            # Opened directly in a tab, an SVG would otherwise run scripts on this origin.
            self._send_bytes(200, data, ctype, {"Content-Security-Policy": "sandbox"})

        def _write_sse(self, event: str, data: str) -> None:
            lines = [f"event: {event}"] + [f"data: {part}" for part in data.split("\n")]
            self.wfile.write(("\n".join(lines) + "\n\n").encode("utf-8"))
            self.wfile.flush()

        def _serve_events(self) -> None:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream; charset=utf-8")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            q = session.add_sse_client()
            try:
                self._write_sse("full", session.render_notebook_html())
                with session.lock:
                    cursor = session.cursor if session.line_sync else None
                    input_request = session._input_request
                if cursor:
                    # a page opened or reconnected lands on the cursor line
                    self._write_sse("cursor", json.dumps(cursor))
                if input_request:
                    self._write_sse("stdin", json.dumps(input_request))
                while not session.shutdown_event.is_set():
                    try:
                        item = q.get(timeout=15.0)
                    except queue.Empty:
                        self.wfile.write(b": keepalive\n\n")
                        self.wfile.flush()
                        continue
                    if item is None:
                        break
                    self._write_sse(item[0], item[1])
                    if item[0] == "shutdown":
                        break
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            finally:
                session.remove_sse_client(q)
                self.close_connection = True

        def do_GET(self) -> None:
            auth = self._authorize()
            if auth is None:
                return
            parsed, query = auth
            if parsed.path == "/":
                nonce = secrets.token_urlsafe(16)
                body = session.render_page(nonce=nonce).encode("utf-8")
                headers = {"Content-Security-Policy": _page_csp(nonce, session.preview_apps)}
                self._send_bytes(200, body, "text/html; charset=utf-8", headers)
            elif parsed.path == "/export":
                self._serve_export(query)
            elif parsed.path == "/asset":
                self._serve_asset(query)
            elif parsed.path == "/events":
                self._serve_events()
            else:
                self._send_bytes(404, b"Not found", "text/plain; charset=utf-8")

        def do_POST(self) -> None:
            auth = self._authorize(require_origin=True)
            if auth is None:
                return
            parsed, _query = auth
            if parsed.path != "/action":
                self._send_bytes(404, b"Not found", "text/plain; charset=utf-8")
                return
            length = _safe_int(self.headers.get("Content-Length", "0"))
            if length is None or length < 0 or length > MAX_POST_BYTES:
                self._send_bytes(400, b"Invalid Content-Length", "text/plain; charset=utf-8")
                return
            try:
                raw = self.rfile.read(length) if length > 0 else b""
                payload = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception:
                self._send_bytes(400, b"Invalid JSON", "text/plain; charset=utf-8")
                return
            result = session.handle_browser_action(payload)
            self._send_bytes(
                200 if result.get("ok") else 400,
                json.dumps(result).encode("utf-8"),
                "application/json; charset=utf-8",
            )

    return Handler


def start_http_server(session: NotebookSession, port: int = 0) -> ThreadingHTTPServer:
    httpd = ThreadingHTTPServer(("127.0.0.1", port), make_handler(session))
    httpd.daemon_threads = True
    session.port = httpd.server_address[1]
    thread = threading.Thread(target=httpd.serve_forever, name="ipynb-http", daemon=True)
    thread.start()
    return httpd


def bind_error(port: int, exc: OSError) -> str:
    if exc.errno == errno.EADDRINUSE:
        return f"port {port} is already in use; pick another or set port = nil for a random one"
    return f"cannot listen on 127.0.0.1:{port}: {exc.strerror or exc}"


def main() -> int:
    parser = argparse.ArgumentParser(description="ipynb-peek preview and kernel server")
    parser.add_argument(
        "--preview-html", action="store_true", help="render raw HTML in markdown cells"
    )
    parser.add_argument(
        "--preview-apps",
        action="store_true",
        help="embed local apps (Gradio, IFrame) from kernel outputs in sandboxed frames",
    )
    parser.add_argument("--port", type=int, default=0, help="fixed port (default: random)")
    parser.add_argument(
        "--line-sync", action="store_true", help="sync the preview with the cursor line"
    )
    parser.add_argument(
        "--live-outputs",
        action="store_true",
        help="report a running cell's outputs to Neovim while it runs",
    )
    args = parser.parse_args()

    session = NotebookSession()
    session.preview_html = args.preview_html
    session.line_sync = args.line_sync
    session.preview_apps = args.preview_apps
    session.live_outputs = args.live_outputs
    # A fixed port may still be held by the previous server while it shuts down.
    deadline = time.monotonic() + (1.5 if args.port else 0)
    while True:
        try:
            httpd = start_http_server(session, args.port)
            break
        except OSError as exc:
            if exc.errno == errno.EADDRINUSE and time.monotonic() < deadline:
                time.sleep(0.1)
                continue
            session.emit({"type": "fatal", "error": bind_error(args.port, exc)})
            return 2

    def _handle_sig(_signum: int, _frame: Any) -> None:
        # Never acquire locks inside a signal handler; unwind to finally:.
        session.shutdown_event.set()
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, _handle_sig)
    signal.signal(signal.SIGINT, _handle_sig)

    url = f"http://127.0.0.1:{session.port}/?token={session.token}"
    session.emit({"type": "ready", "port": session.port, "token": session.token, "url": url})

    try:
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except Exception as exc:
                sys.stderr.write(f"malformed stdin JSON: {exc}\n")
                sys.stderr.flush()
                continue
            req_id = msg.get("id") if isinstance(msg, dict) else None
            result = session.dispatch(msg)
            if req_id is not None:
                session.emit({"type": "response", "id": req_id, **result})
    except SystemExit:
        pass
    finally:
        # Release the port first so a restart on a fixed port binds quickly.
        httpd.shutdown()
        httpd.server_close()
        session.close()

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
