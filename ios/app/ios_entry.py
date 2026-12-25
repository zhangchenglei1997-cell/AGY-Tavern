"""AGY-Tavern Python runtime entrypoint for the iOS app.

This mirrors ``android/app/src/main/python/android_entry.py``, but the embedded
Python runtime is handed both:

* ``data_root`` -- a writable directory (``Documents/agy_tavern_home``) where
  user data and the seeded web/asset tree live;
* ``resource_path`` -- the read-only bundle resource directory, containing
  ``app/`` (Python modules), ``app_packages/`` (third-party wheels) and
  ``agy_tavern/`` (bundled ``web/`` and default ``data/`` assets).

The bundled ``web/`` and default ``data/`` trees are seeded into the writable
data root on first launch. Existing user files are never overwritten; runtime
state and sensitive configs are skipped on seed.
"""

from __future__ import annotations

import json
import os
import shutil
import socket
import sys
import threading
from pathlib import Path
from typing import Any

_SERVER_LOCK = threading.Lock()
_SERVER: Any = None
_ACTIVE_PORT: int = 0

# Top-level directories under the bundled default data tree that hold runtime
# state. Their contents are never seeded (only a ``.gitkeep`` placeholder may
# travel along, but it has no runtime effect).
_DATA_SKIP_DIRS = {"sessions", "novels"}

# Prefixes of data subdirectories that hold caches / generated content and must
# not be copied into a fresh install.
_DATA_SKIP_DIR_PREFIXES = (
    "voice_cache",
    "cg",
    "sprites",
    "agy_cli_sandbox",
    "reader",
    "reader_covers",
    "workshop_cover_cache",
    ".history",
    ".cache",
    "update_backups",
)

# Sensitive per-install JSON files that must never be seeded from the bundle.
_DATA_SKIP_FILES = {
    "config.json",
    "api_config.json",
    "ext_engines.json",
    "directives.json",
    "agy_cli_config.json",
    "agy_cli_cache.json",
    "companion_auth.json",
    "reader_progress.json",
    "reader_bookshelf_meta.json",
    "deleted_builtins.json",
    "codex_templates.json",
}

_SKIP_SUFFIXES = {".pyc", ".pyo", ".lnk"}


def _is_data_excluded(rel: Path) -> bool:
    """Return True if a bundled default-data file must not be seeded."""
    parts = rel.parts
    if not parts:
        return True
    if parts[0] in _DATA_SKIP_DIRS:
        # Keep placeholders only; they carry no user data.
        return rel.name != ".gitkeep"
    if parts[0] in _DATA_SKIP_DIR_PREFIXES:
        return True
    if rel.name in _DATA_SKIP_FILES:
        return True
    return False


def _load_deleted_builtins(data_dir: Path) -> set[str]:
    """Read data/deleted_builtins.json (same format as the Android launcher)."""
    path = data_dir / "deleted_builtins.json"
    if not path.is_file():
        return set()
    try:
        raw = path.read_text(encoding="utf-8-sig").strip()
        if not raw:
            return set()
        parsed = json.loads(raw)
        items = parsed if isinstance(parsed, list) else (parsed.get("paths") or [])
        out: set[str] = set()
        for item in items:
            p = str(item or "").replace("\\", "/").strip().lstrip("/")
            if p and ".." not in p:
                out.add(p)
        return out
    except Exception:
        return set()


def _seed_tree(
    src: Path,
    dst: Path,
    skip_user_files: bool,
    overwrite: bool = False,
    skip_rel_paths: set[str] | None = None,
    current_rel: str = "",
) -> None:
    """Copy bundled files from ``src`` into ``dst``.

    :param skip_user_files: When True, apply the default-data exclusion rules
        (sessions/novels, caches, sensitive JSON). Used for the ``data`` tree;
        the ``web`` tree seeds wholesale.
    :param overwrite: Replace existing files. Used for static ``web`` assets so
        a newly installed IPA never runs an old frontend; never for user data.
    :param skip_rel_paths: Normalized relative paths (e.g. ``data/avatars/x.png``)
        recorded as deleted built-ins; these must not be resurrected on launch.
    """
    if not src.is_dir():
        return
    skip = skip_rel_paths or set()
    for src_file in src.rglob("*"):
        if not src_file.is_file():
            continue
        rel = src_file.relative_to(src)
        if "__pycache__" in rel.parts:
            continue
        if src_file.suffix.lower() in _SKIP_SUFFIXES:
            continue
        if skip_user_files and _is_data_excluded(rel):
            continue
        rel_posix = rel.as_posix()
        candidate_rel = f"{current_rel}/{rel_posix}" if current_rel else rel_posix
        if candidate_rel in skip or rel_posix in skip:
            # Built-ins the user explicitly deleted must never be resurrected.
            continue
        dst_file = dst / rel
        if dst_file.exists() and not overwrite:
            # Preserve whatever the user has already stored.
            continue
        dst_file.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src_file, dst_file)


def _find_free_port(preferred: int = 8765) -> int:
    """Scan upward from ``preferred`` for a free loopback port."""
    start = max(int(preferred or 0), 0)
    for port in range(start, start + 20):
        probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            probe.bind(("127.0.0.1", port))
            return int(probe.getsockname()[1])
        except OSError:
            continue
        finally:
            probe.close()
    probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    probe.bind(("127.0.0.1", 0))
    free = int(probe.getsockname()[1])
    probe.close()
    return free


def _configure_sys_path(resource_path: Path) -> None:
    """Make bundled Python modules and third-party packages importable."""
    app_dir = resource_path / "app"
    packages_dir = resource_path / "app_packages"
    # Append in order so bundled app modules take precedence over third-party
    # packages, without jumping ahead of the interpreter's stdlib entries.
    for directory in (app_dir, packages_dir):
        if directory.is_dir():
            candidate = str(directory)
            if candidate not in sys.path:
                sys.path.append(candidate)


def _configure_certifi() -> None:
    """Point the SSL CA bundle at certifi when it is bundled."""
    try:
        import certifi  # type: ignore[import-not-found]
    except Exception:
        return
    ca_path = certifi.where()
    if ca_path and os.path.exists(ca_path):
        os.environ.setdefault("SSL_CERT_FILE", ca_path)
        os.environ.setdefault("REQUESTS_CA_BUNDLE", ca_path)


def _install_ios_runtime_guards() -> None:
    """The iOS app bundle is read-only: block desktop-style hot updates/restores."""
    try:
        import core.updater as updater  # type: ignore[import-not-found]

        def _blocked_apply(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
            return {
                "ok": False,
                "error": "iOS 客户端为只读内置包，不支持热更新覆盖。请下载新版未签名 IPA 并重新自签安装（App 内存档会自动保留）。",
            }

        def _blocked_restore(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
            return {
                "ok": False,
                "error": "iOS 客户端不支持源码备份还原，请更新 IPA 后重新签名安装。",
            }

        def _blocked_open(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
            return {"ok": False, "error": "iOS 客户端不支持打开电脑端的备份目录。"}

        updater.apply_hot_update = _blocked_apply
        updater.restore_update_backup = _blocked_restore
        updater.open_update_backups_dir = _blocked_open
    except Exception:
        # Never prevent the app from starting just because the updater changed upstream.
        pass


def start_server(
    data_root: str,
    resource_path: str,
    preferred_port: int = 8765,
) -> int:
    """Start the AGY-Tavern local HTTP server idempotently.

    :param data_root: Writable root directory for user data; created if missing.
    :param resource_path: Read-only bundle resource directory.
    :param preferred_port: Preferred loopback port; scanned upward if busy.
    :return: The bound port on success. Raises on failure so the host layer
        can surface an ``NSError``.
    """
    global _SERVER, _ACTIVE_PORT

    with _SERVER_LOCK:
        if _SERVER is not None and _ACTIVE_PORT > 0:
            return _ACTIVE_PORT

        data_root_p = Path(data_root).resolve()
        data_root_p.mkdir(parents=True, exist_ok=True)
        os.environ["AGY_TAVERN_DATA_ROOT"] = str(data_root_p)

        resource_p = Path(resource_path)
        _configure_sys_path(resource_p)

        # Always refresh static web assets from the bundle, then seed default
        # data files only if missing (never overwrite user saves or built-ins
        # the user explicitly deleted).
        bundled_web = resource_p / "agy_tavern" / "web"
        bundled_data = resource_p / "agy_tavern" / "data"
        web_dir = data_root_p / "web"
        if web_dir.exists():
            shutil.rmtree(web_dir, ignore_errors=True)
        _seed_tree(bundled_web, web_dir, skip_user_files=False, overwrite=True)
        deleted_builtins = _load_deleted_builtins(data_root_p / "data")
        _seed_tree(
            bundled_data,
            data_root_p / "data",
            skip_user_files=True,
            overwrite=False,
            skip_rel_paths=deleted_builtins,
            current_rel="data",
        )

        _configure_certifi()
        _install_ios_runtime_guards()

        import web_ui  # type: ignore[import-not-found]
        from core.session import TavernStore  # type: ignore[import-not-found]

        store = TavernStore(data_root_p)
        web_ui.TavernRequestHandler.store = store
        web_ui.WEB_DIR = data_root_p / "web"

        port = _find_free_port(int(preferred_port or 8765))
        web_ui.ThreadingHTTPServer.allow_reuse_address = True
        server = web_ui.ThreadingHTTPServer(
            ("127.0.0.1", port),
            web_ui.TavernRequestHandler,
        )
        server.daemon_threads = True

        worker = threading.Thread(
            target=server.serve_forever,
            name="agy-tavern-http",
            daemon=True,
        )
        worker.start()

        _SERVER = server
        _ACTIVE_PORT = port
        return port


def get_active_port() -> int:
    """Return the currently bound port, or 0 when no server runs."""
    return _ACTIVE_PORT


def stop_server() -> None:
    """Stop the running server. Idempotent and safe to call when idle."""
    global _SERVER, _ACTIVE_PORT

    with _SERVER_LOCK:
        if _SERVER is None:
            return
        try:
            _SERVER.shutdown()
            _SERVER.server_close()
        except Exception:
            pass
        _SERVER = None
        _ACTIVE_PORT = 0
