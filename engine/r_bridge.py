"""R subprocess bridge for evidence-synthesis methods.

The engine never imports R in-process (no ``rpy2``). Calls go to a small pool
of persistent ``Rscript --vanilla r_scripts/worker.R`` processes (see
``_RPool``), which load the dispatcher once and then answer one JSON request
per line. If the pool cannot start, each call falls back to spawning
``Rscript --vanilla r_scripts/dispatch.R`` with the request on stdin. Either way
the reply is a single JSON envelope::

    {"ok": true, "action": "pool", "result": {...}, "warnings": [], "session": {...}}
    {"ok": false, "action": "pool", "errors": ["..."], "warnings": [...]}

R is located, in order:

1. ``STATISTICS_R_HOME`` (set by the Tauri launcher to the bundled runtime).
2. ``engine/r/<platform>/`` (the bundle produced by ``scripts/build_r_bundle.*``).
3. ``Rscript`` on ``PATH`` (developer machines only).

Design notes
------------
* ``--vanilla`` guarantees no user profile/site file changes behaviour.
* The bundled ``library/`` is treated as read-only; only the temp dir is writable.
* JSON flows over stdin/stdout so no argument is ever interpolated into R source.
"""

from __future__ import annotations

import atexit
import collections
import json
import os
import platform
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
from pathlib import Path
from typing import Any

import cancellation

ENGINE_DIR = Path(__file__).resolve().parent
R_DIR = ENGINE_DIR / "r"
R_SCRIPTS_DIR = ENGINE_DIR / "r_scripts"
DISPATCH = R_SCRIPTS_DIR / "dispatch.R"
WORKER = R_SCRIPTS_DIR / "worker.R"
# A safety net, not the way to stop a long analysis: jobs can be cancelled
# (cancellation.py), so slow but legitimate R work such as multiple imputation
# or simulation-based power is no longer killed after a minute.
DEFAULT_TIMEOUT = float(os.environ.get("STATISTICS_R_TIMEOUT") or 1800.0)
_HEALTH_TIMEOUT = 20.0

# Sticky availability cache (see r_available): once R has answered, stay True.
_AVAILABLE: bool = False


class RNotAvailable(RuntimeError):
    """Raised when no usable Rscript can be found or started."""


class RComputationError(RuntimeError):
    """Raised when an R action runs but fails."""

    def __init__(self, message: str, *, errors: list[str] | None = None):
        super().__init__(message)
        self.errors = errors or [message]


# ── dataset columns sent to R ───────────────────────────────────────────────
# Columns reach R in params["data"]. Small ones travel as JSON lists. Columns
# of BINARY_MIN_ROWS rows or more travel as raw binary blocks in a temporary
# file that dispatch.R reads with readBin(): 8-byte doubles for numeric
# columns, 4-byte level codes plus the level list for text columns. R then
# gets ready-made vectors instead of parsing millions of JSON values one by
# one (a 1M-row t-test went from 73 s to a few seconds). The values R sees
# are identical either way; column types whose JSON form is subtle (logical,
# mixed objects, dates) always use JSON.
BINARY_MIN_ROWS = 2000


def _jsonable(value: Any) -> Any:
    """Convert pandas/numpy scalars to JSON-safe Python values (NaN -> None)."""
    import pandas as pd

    if value is None:
        return None
    try:
        if pd.isna(value):
            return None
    except (TypeError, ValueError):
        pass
    if hasattr(value, "item"):
        try:
            return value.item()
        except (ValueError, AttributeError):
            pass
    if isinstance(value, (str, int, float, bool)):
        return value
    # Structured options (the profiler's settings) stay structured, not their repr.
    if isinstance(value, dict):
        return {str(k): _jsonable(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_jsonable(v) for v in value]
    return str(value)


class RColumn:
    """A dataset column bound for R (see the comment above)."""

    __slots__ = ("name", "series")

    def __init__(self, name: str, series):
        self.name = name
        self.series = series

    def __len__(self) -> int:
        return len(self.series)

    def tolist(self) -> list[Any]:
        """The JSON form: one JSON-safe value per row (missing -> None)."""
        return [_jsonable(v) for v in self.series.tolist()]


def _json_default(obj: Any) -> Any:
    if isinstance(obj, RColumn):
        return obj.tolist()
    raise TypeError(f"Object of type {type(obj).__name__} is not JSON serializable")


def _binary_block(series) -> tuple[str, bytes, list[str] | None] | None:
    """Encode a column as (kind, bytes, levels), or None to keep it as JSON."""
    import numpy as np
    import pandas as pd

    dtype = series.dtype
    if pd.api.types.is_bool_dtype(dtype) or pd.api.types.is_complex_dtype(dtype):
        return None
    if pd.api.types.is_numeric_dtype(dtype):
        values = series.to_numpy(dtype="<f8", na_value=np.nan)
        return "f64", values.tobytes(), None
    if isinstance(dtype, pd.CategoricalDtype):
        if not all(isinstance(c, str) for c in dtype.categories):
            return None
        codes = series.cat.codes.to_numpy(dtype="<i4")  # -1 = missing
        return "codes", codes.tobytes(), [str(c) for c in dtype.categories]
    if pd.api.types.is_object_dtype(dtype) or pd.api.types.is_string_dtype(dtype):
        if pd.api.types.infer_dtype(series, skipna=True) != "string":
            return None  # mixed or non-text objects: JSON keeps their exact form
        codes, uniques = pd.factorize(series, use_na_sentinel=True)
        return "codes", codes.astype("<i4").tobytes(), [str(u) for u in uniques]
    return None


def _pack_columns(params: Any) -> tuple[Any, str | None]:
    """Move large columns of params["data"] into a binary file for R.

    Returns the params to send and the file to delete after the request.
    """
    data = params.get("data") if isinstance(params, dict) else None
    if not isinstance(data, dict) or not any(isinstance(v, RColumn) for v in data.values()):
        return params, None
    out: dict[str, Any] = {}
    blocks: list[dict[str, Any]] = []
    columns: list[dict[str, Any]] = []
    by_name: dict[str, int] = {}  # a column sent under several keys is written once
    handle, path = None, None
    try:
        for key, value in data.items():
            if not isinstance(value, RColumn):
                out[key] = value
                continue
            index = by_name.get(value.name)
            if index is None and len(value) >= BINARY_MIN_ROWS:
                encoded = _binary_block(value.series)
                if encoded is not None:
                    kind, raw, levels = encoded
                    if handle is None:
                        tmp_dir = os.environ.get("STATISTICS_TMP") or tempfile.gettempdir()
                        fd, path = tempfile.mkstemp(prefix="sd-columns-", suffix=".bin", dir=tmp_dir)
                        handle = os.fdopen(fd, "wb")
                    block = {"kind": kind, "offset": handle.tell(), "length": len(value)}
                    if levels is not None:
                        block["levels"] = levels
                    handle.write(raw)
                    blocks.append(block)
                    index = by_name[value.name] = len(blocks) - 1
            if index is None:
                out[key] = value.tolist()
            else:
                columns.append({"key": key, "block": index})
    except BaseException:
        if handle is not None:
            handle.close()
            os.unlink(path)
        raise
    if handle is None:
        return {**params, "data": out}, None
    handle.close()
    packed = {**params, "data": out, "data_binary": {
        "path": path, "blocks": blocks, "columns": columns, "order": list(data),
    }}
    return packed, path


def _unpack_result_vectors(envelope: dict[str, Any]) -> dict[str, Any]:
    """Restore large numeric result vectors R sent as binary blocks.

    dispatch.R's .pack_large_vectors replaces each with
    ``{"__sd_binary__": {"offset", "length"}}`` and names the file in
    ``binary_path``. Missing values come back as None, as from JSON.
    """
    path = envelope.pop("binary_path", None) if isinstance(envelope, dict) else None
    if not path:
        return envelope
    try:
        with open(path, "rb") as fh:
            raw = fh.read()
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass
    import numpy as np

    def walk(obj: Any) -> Any:
        if isinstance(obj, dict):
            spec = obj.get("__sd_binary__") if len(obj) == 1 else None
            if isinstance(spec, dict):
                values = np.frombuffer(raw, dtype="<f8", count=int(spec["length"]),
                                       offset=int(spec["offset"])).tolist()
                return [None if v != v else v for v in values]  # NaN / NA -> None
            return {k: walk(v) for k, v in obj.items()}
        if isinstance(obj, list):
            return [walk(v) for v in obj]
        return obj

    envelope["result"] = walk(envelope.get("result"))
    return envelope


def _platform_key() -> str:
    system = platform.system().lower()
    machine = platform.machine().lower()
    if system == "windows":
        return "win-x64"
    if system == "darwin":
        return "macos-arm64" if machine in ("arm64", "aarch64") else "macos-x64"
    return "linux-x64"


def _strip_verbatim(path: str) -> str:
    """``\\\\?\\C:\\x`` -> ``C:\\x``: R cannot start from an extended-length path
    (R_HOME / Rscript), which an older desktop shell passed in."""
    if path.startswith("\\\\?\\UNC\\"):
        return "\\\\" + path[8:]
    if path.startswith("\\\\?\\") and len(path) > 5 and path[5] == ":":
        return path[4:]
    return path


def _bundle_root() -> Path | None:
    """Return the root of the bundled R runtime, if present."""
    env = os.environ.get("STATISTICS_R_HOME")
    if env and env.strip():
        p = Path(_strip_verbatim(env.strip()))
        if p.is_dir():
            return p
    candidate = R_DIR / _platform_key()
    if candidate.is_dir():
        return candidate
    return None


def find_rscript() -> str:
    """Locate the Rscript executable, raising ``RNotAvailable`` if absent."""
    root = _bundle_root()
    if root is not None:
        for rel in ("bin/Rscript.exe", "bin/Rscript", "Rscript.exe", "Rscript"):
            exe = root / rel
            if exe.exists():
                return str(exe)
    found = shutil.which("Rscript") or shutil.which("Rscript.exe")
    if found:
        return found
    raise RNotAvailable(
        "Rscript not found. Mishkah Stats ships a bundled R runtime; "
        "if it is missing, reinstall the app or place a portable R in "
        f"{R_DIR / _platform_key()} (see engine/r/manifest.json)."
    )


def _r_env() -> dict[str, str]:
    """Environment for R subprocesses: bundled library, writable temp."""
    env = os.environ.copy()
    root = _bundle_root()
    if root is not None:
        env.setdefault("R_HOME", str(root))
        # On macOS and Linux, Rscript starts ``$RHOME/bin/R``; without RHOME it uses
        # the folder R was built for, which does not exist inside an installed app.
        env.setdefault("RHOME", str(root))
        lib = root / "library"
        if lib.is_dir():
            env["R_LIBS_USER"] = str(lib)
            env["R_LIBS"] = str(lib)
    # Keep any accidental user library out of the picture for reproducibility.
    env.setdefault("R_ENVIRON_USER", os.devnull)
    return env


def _popen_kwargs() -> dict:
    """Run R in its own process group so a cancel can kill the whole tree."""
    if os.name == "nt":
        return {"creationflags": subprocess.CREATE_NEW_PROCESS_GROUP}
    return {"start_new_session": True}


def _kill(proc: subprocess.Popen) -> None:
    """Best-effort termination of an R child (and anything it spawned)."""
    if proc.poll() is not None:
        return
    try:
        if os.name == "nt":
            subprocess.run(
                ["taskkill", "/F", "/T", "/PID", str(proc.pid)],
                capture_output=True, check=False,
            )
        else:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
    except Exception:  # pragma: no cover — best effort
        try:
            proc.kill()
        except Exception:
            pass


def spawn_r(action: str, params: dict[str, Any] | None = None):
    """Start an R action without waiting. Returns ``(proc, payload)``.

    The caller writes ``payload`` to the process's stdin and reads the JSON
    envelope from stdout (see :func:`parse_envelope`). This is the cancelable
    counterpart to :func:`run_r`, used by the user-scripting runner.
    """
    rscript = find_rscript()
    if not DISPATCH.exists():
        raise RNotAvailable(f"R dispatcher missing: {DISPATCH}")
    payload = json.dumps({"action": action, "params": params or {}}, default=_json_default)
    env = _r_env()
    env.setdefault("TMPDIR", os.environ.get("STATISTICS_TMP") or tempfile.gettempdir())
    try:
        proc = subprocess.Popen(
            [rscript, "--vanilla", str(DISPATCH)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            env=env,
            **_popen_kwargs(),
        )
    except OSError as exc:
        raise RNotAvailable(f"failed to start Rscript: {exc}") from exc
    return proc, payload


def _check_envelope(envelope: dict[str, Any], action: str) -> dict[str, Any]:
    if not envelope.get("ok", False):
        errors = envelope.get("errors") or ["unknown R error"]
        raise RComputationError(
            f"R action '{action}' failed: {errors[0]}", errors=errors
        )
    return envelope


def parse_envelope(out: str, err: str, action: str, returncode: int,
                   check: bool = True) -> dict[str, Any]:
    """Validate and decode the JSON envelope printed by the R dispatcher."""
    out = (out or "").strip()
    if not out:
        detail = (err or "").strip()[:2000] or f"exit code {returncode}"
        raise RComputationError(f"R action '{action}' produced no output: {detail}")
    try:
        envelope = json.loads(out)
    except json.JSONDecodeError as exc:
        detail = (out or "")[-1000:]
        raise RComputationError(
            f"R action '{action}' returned invalid JSON: {detail}"
        ) from exc
    return _check_envelope(envelope, action) if check else envelope


# ── persistent worker pool ──────────────────────────────────────────────────

_READY = "\x1eSDREADY"
_RESP = "\x1eSDRESP "
_WORKER_STARTUP_TIMEOUT = 120.0
# Recycle a worker after this many requests to bound leaks (memory, globals).
_WORKER_MAX_REQUESTS = 200


class _WorkerDied(RuntimeError):
    """The worker process exited mid-request."""


class _RWorker:
    """One long-lived ``Rscript worker.R`` process, used by one thread at a time."""

    def __init__(self):
        rscript = find_rscript()
        if not WORKER.exists():
            raise RNotAvailable(f"R worker missing: {WORKER}")
        env = _r_env()
        tmp = os.environ.get("STATISTICS_TMP") or tempfile.gettempdir()
        env.setdefault("TMPDIR", tmp)
        try:
            self.proc = subprocess.Popen(
                [rscript, "--vanilla", str(WORKER)],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                errors="replace",
                env=env,
                # Stray files (e.g. Rplots.pdf) land in temp, not the engine dir.
                cwd=tmp,
                **_popen_kwargs(),
            )
        except OSError as exc:
            raise RNotAvailable(f"failed to start Rscript: {exc}") from exc
        self.served = 0
        self._replies: queue.Queue[str | None] = queue.Queue()
        self._ready = threading.Event()
        self._stderr: collections.deque[str] = collections.deque(maxlen=40)
        threading.Thread(target=self._read_stdout, daemon=True).start()
        threading.Thread(target=self._read_stderr, daemon=True).start()
        if not self._ready.wait(_WORKER_STARTUP_TIMEOUT) or not self.alive():
            detail = self.stderr_tail()
            self.close()
            raise RNotAvailable(f"R worker failed to start: {detail or 'no output'}")

    def _read_stdout(self):
        for line in self.proc.stdout:
            line = line.rstrip("\r\n")
            if line.startswith(_RESP):
                self._replies.put(line[len(_RESP):])
            elif line.startswith(_READY):
                self._ready.set()
            # Anything else is package chatter on stdout; ignore it.
        self._ready.set()
        self._replies.put(None)  # EOF: the process is gone

    def _read_stderr(self):
        for line in self.proc.stderr:
            self._stderr.append(line.rstrip())

    def stderr_tail(self) -> str:
        return "\n".join(self._stderr)[-2000:]

    def alive(self) -> bool:
        return self.proc.poll() is None

    def request(self, action: str, params: dict[str, Any], timeout: float) -> dict[str, Any]:
        line = json.dumps({"action": action, "params": params}, separators=(",", ":"),
                          default=_json_default)
        try:
            self.proc.stdin.write(line + "\n")
            self.proc.stdin.flush()
        except (OSError, ValueError) as exc:
            raise _WorkerDied(f"R worker stdin closed: {exc}") from exc
        try:
            reply = self._replies.get(timeout=timeout)
        except queue.Empty:
            self.close()
            raise RComputationError(f"R action '{action}' timed out after {timeout:g}s")
        if reply is None:
            raise _WorkerDied(f"R worker exited during '{action}': {self.stderr_tail()}")
        self.served += 1
        try:
            return json.loads(reply)
        except json.JSONDecodeError as exc:
            raise RComputationError(
                f"R action '{action}' returned invalid JSON: {reply[-1000:]}"
            ) from exc

    def close(self):
        try:
            self.proc.stdin.close()
            self.proc.wait(timeout=2)
        except Exception:
            pass
        _kill(self.proc)

    def kill(self):
        """Terminate at once (a cancelled job); a busy R never reads stdin EOF."""
        _kill(self.proc)


class _RPool:
    """Up to ``size`` persistent workers, created on demand and reused.

    ``run`` returns the raw envelope. A worker that dies mid-request is
    discarded and the request is retried once as a one-shot process, so a
    crash in one call never poisons the next.
    """

    def __init__(self, size: int):
        self.size = max(1, size)
        self._idle: queue.LifoQueue[_RWorker] = queue.LifoQueue()
        self._lock = threading.Lock()
        self._count = 0
        self._all: set[_RWorker] = set()

    def _acquire(self) -> _RWorker:
        try:
            return self._idle.get_nowait()
        except queue.Empty:
            pass
        with self._lock:
            create = self._count < self.size
            if create:
                self._count += 1
        if not create:
            # Wait for a free worker, but stop waiting if the job is cancelled.
            while True:
                try:
                    return self._idle.get(timeout=0.25)
                except queue.Empty:
                    cancellation.check()
        try:
            worker = _RWorker()
        except Exception:
            with self._lock:
                self._count -= 1
            raise
        with self._lock:
            self._all.add(worker)
        return worker

    def _discard(self, worker: _RWorker):
        worker.close()
        with self._lock:
            self._all.discard(worker)
            self._count -= 1

    def _release(self, worker: _RWorker):
        if worker.alive() and worker.served < _WORKER_MAX_REQUESTS:
            self._idle.put(worker)
        else:
            self._discard(worker)

    def run(self, action: str, params: dict[str, Any], timeout: float) -> dict[str, Any]:
        cancellation.check()
        worker = self._acquire()
        try:
            # Cancelling the job kills this worker at once, which ends the request.
            with cancellation.on_cancel(worker.kill):
                envelope = worker.request(action, params, timeout)
        except _WorkerDied:
            self._discard(worker)
            cancellation.check()  # killed by a cancel: stop, do not retry
            return _run_once(action, params, timeout)
        except BaseException:
            self._release(worker)  # a timed-out worker is dead and gets discarded
            raise
        self._release(worker)
        return envelope

    def warm(self):
        """Start one worker ahead of the first request."""
        self._release(self._acquire())

    def shutdown(self):
        with self._lock:
            workers = list(self._all)
            self._all.clear()
            self._count = 0
        for worker in workers:
            worker.close()


_POOL: _RPool | None = None
_POOL_FAILED = False
_POOL_LOCK = threading.Lock()


def _pool_enabled() -> bool:
    return os.environ.get("STATISTICS_R_POOL", "1").strip().lower() not in ("0", "false", "no")


def _get_pool() -> _RPool | None:
    """The shared pool, or None when disabled or when workers cannot start."""
    global _POOL
    if _POOL_FAILED or not _pool_enabled():
        return None
    with _POOL_LOCK:
        if _POOL is None:
            size = int(os.environ.get("STATISTICS_R_POOL_SIZE") or min(2, os.cpu_count() or 1))
            _POOL = _RPool(size)
    return _POOL


def warm_pool() -> None:
    """Start the first worker in the background (called at engine start-up)."""
    def _warm():
        pool = _get_pool()
        if pool is not None:
            try:
                pool.warm()
            except Exception:
                pass

    threading.Thread(target=_warm, daemon=True).start()


def shutdown_pool() -> None:
    global _POOL
    with _POOL_LOCK:
        pool, _POOL = _POOL, None
    if pool is not None:
        pool.shutdown()


atexit.register(shutdown_pool)


def _run_once(action: str, params: dict[str, Any], timeout: float) -> dict[str, Any]:
    """One-shot ``Rscript dispatch.R`` call; returns the raw envelope."""
    cancellation.check()
    proc, payload = spawn_r(action, params)
    try:
        with cancellation.on_cancel(lambda: _kill(proc)):
            out, err = proc.communicate(input=payload, timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        _kill(proc)
        raise RComputationError(
            f"R action '{action}' timed out after {timeout:g}s"
        ) from exc
    except cancellation.JobCancelled:
        _kill(proc)
        raise
    cancellation.check()  # the process was killed by a cancel
    return parse_envelope(out, err, action, proc.returncode, check=False)


def _run_raw(
    action: str,
    params: dict[str, Any],
    timeout: float = DEFAULT_TIMEOUT,
) -> dict[str, Any]:
    global _POOL_FAILED
    params, column_file = _pack_columns(params)
    try:
        pool = _get_pool()
        envelope = None
        if pool is not None:
            try:
                envelope = pool.run(action, params, timeout)
            except RNotAvailable:
                # Workers cannot start here; use one-shot processes from now on.
                _POOL_FAILED = True
        if envelope is None:
            envelope = _run_once(action, params, timeout)
    finally:
        if column_file:
            try:
                os.unlink(column_file)
            except OSError:
                pass
    return _check_envelope(_unpack_result_vectors(envelope), action)


def run_r(
    action: str,
    params: dict[str, Any] | None = None,
    timeout: float = DEFAULT_TIMEOUT,
) -> dict[str, Any]:
    """Run an R action and return its ``result`` payload.

    Raises
    ------
    RNotAvailable
        No Rscript could be found/started.
    RComputationError
        R ran but the action failed.
    """
    return _run_raw(action, params or {}, timeout)["result"]


def r_available() -> bool:
    """Cheap availability probe (Rscript runs and prints ok).

    Sticky once True: a transient ping timeout under load must not flip a
    working runtime to "unavailable" (which would spuriously skip R-backed
    tests / fall back to Python).
    """
    global _AVAILABLE
    if _AVAILABLE:
        return True
    try:
        envelope = _run_raw("ping", {}, timeout=_HEALTH_TIMEOUT)
        ok = bool(envelope.get("result", {}).get("pong"))
    except (RNotAvailable, RComputationError):
        ok = False
    if ok:
        _AVAILABLE = True
    return ok


def r_version() -> str | None:
    try:
        return run_r("version", {}, timeout=_HEALTH_TIMEOUT).get("version")
    except (RNotAvailable, RComputationError):
        return None


def r_session() -> dict[str, Any]:
    """Return R + loaded package versions (provenance for reproducibility)."""
    try:
        return run_r("session", {}, timeout=_HEALTH_TIMEOUT)
    except (RNotAvailable, RComputationError) as exc:
        return {"r_available": False, "error": str(exc)}


def r_packages_installed() -> dict[str, str]:
    try:
        return run_r("packages", {}, timeout=_HEALTH_TIMEOUT).get("packages", {})
    except (RNotAvailable, RComputationError):
        return {}


def r_health() -> dict[str, Any]:
    """Aggregate health used by ``GET /api/r/health``."""
    manifest = _load_manifest()
    expected = [p["name"] for p in manifest.get("packages", [])]
    try:
        rscript = find_rscript()
    except RNotAvailable as exc:
        return {
            "r_available": False,
            "rscript": None,
            "r_version": None,
            "bundled": False,
            "expected_packages": expected,
            "installed_packages": {},
            "missing_packages": expected,
            "error": str(exc),
        }
    installed = r_packages_installed()
    missing = [p for p in expected if p not in installed]
    return {
        "r_available": bool(installed),
        "rscript": rscript,
        "r_version": r_version() if installed else None,
        "bundled": _bundle_root() is not None,
        "expected_packages": expected,
        "installed_packages": installed,
        "missing_packages": missing,
        "error": None if installed else "R is present but the packages list is empty.",
    }


def _load_manifest() -> dict[str, Any]:
    path = R_DIR / "manifest.json"
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {"packages": []}


def r_source(action: str, params: dict[str, Any] | None = None) -> str:
    """Return a standalone, reproducible R script for an action.

    The script embeds the parameters as JSON and sources the same dispatcher,
    so re-running it outside the app yields identical results.
    """
    payload = json.dumps({"action": action, "params": params or {}})
    escaped = payload.replace("\\", "\\\\").replace("'", "\\'")
    dispatch = str(DISPATCH).replace("\\", "/")
    return (
        "# Reproducible meta-analysis script generated by Mishkah Stats.\n"
        "# Requires: R with the packages pinned in engine/r/manifest.json.\n"
        "# Run with:  Rscript --vanilla this_script.R\n"
        'if (!requireNamespace("jsonlite", quietly = TRUE)) {\n'
        '  stop("Package jsonlite is required.")\n'
        "}\n\n"
        f"payload <- jsonlite::fromJSON('{escaped}', simplifyVector = FALSE)\n\n"
        "# Source the canonical dispatcher (bundled with the app).\n"
        f'options(mishkah.r_scripts = "{dispatch.rsplit("/", 1)[0]}")\n'
        f'source("{dispatch}")\n\n'
        "result <- dispatch_action(payload$action, payload$params)\n"
        "print(result)\n"
    )


def is_bundled() -> bool:
    return _bundle_root() is not None


def platform_key() -> str:
    return _platform_key()


__all__ = [
    "RNotAvailable",
    "RComputationError",
    "find_rscript",
    "run_r",
    "spawn_r",
    "parse_envelope",
    "r_available",
    "r_version",
    "r_session",
    "r_packages_installed",
    "r_health",
    "r_source",
    "is_bundled",
    "platform_key",
    "ENGINE_DIR",
    "R_DIR",
]
