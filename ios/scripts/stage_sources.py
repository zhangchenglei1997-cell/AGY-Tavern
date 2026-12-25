#!/usr/bin/env python3
"""Stage AGY-Tavern Python sources and assets into ``ios/AppResources``.

This is the iOS counterpart of the staging block in
``.github/workflows/build_android.yml``. It copies:

* ``web_ui.py``, ``tavern.py``, ``core/``, ``routes/`` and the iOS entrypoint
  into ``AppResources/app/`` (importable by the embedded Python runtime);
* ``web/`` into ``AppResources/agy_tavern/web/``;
* a cleaned default ``data/`` tree into ``AppResources/agy_tavern/data/``.

Only the Python standard library is used so this can run on any CI / local
machine without installed dependencies.

The staged ``AppResources`` directory is a build artifact and is not meant to
be committed.
"""

from __future__ import annotations

import pathlib
import shutil
import sys
import traceback

# ios/scripts/stage_sources.py -> ios -> repo root
REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
IOS_DIR = REPO_ROOT / "ios"
DST_ROOT = IOS_DIR / "AppResources"
APP_DST = DST_ROOT / "app"
WEB_DST = DST_ROOT / "agy_tavern" / "web"
DATA_DST = DST_ROOT / "agy_tavern" / "data"

SKIP_SUFFIXES = {".pyc", ".pyo", ".lnk"}

# Directories under the default data tree whose runtime contents are never
# staged (only a ``.gitkeep`` placeholder is allowed through).
DATA_SKIP_DIRS = {"sessions", "novels"}

# Prefixes of data subdirectories holding caches / generated content.
DATA_SKIP_DIR_PREFIXES = (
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

# Sensitive per-install JSON files excluded from the bundled default data.
DATA_SKIP_FILES = {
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


def _is_data_excluded(rel: pathlib.Path) -> bool:
    parts = rel.parts
    if not parts:
        return True
    if parts[0] in DATA_SKIP_DIRS:
        return rel.name != ".gitkeep"
    if parts[0] in DATA_SKIP_DIR_PREFIXES:
        return True
    if rel.name in DATA_SKIP_FILES:
        return True
    return False


def _copy_file(src: pathlib.Path, dst: pathlib.Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src, dst)


def _copy_module_tree(src_dir: pathlib.Path, dst_dir: pathlib.Path) -> int:
    """Copy a Python module tree, skipping bytecode caches. Returns file count."""
    count = 0
    if not src_dir.is_dir():
        return count
    for path in src_dir.rglob("*"):
        if not path.is_file():
            continue
        rel = path.relative_to(REPO_ROOT)
        if "__pycache__" in rel.parts:
            continue
        if path.suffix.lower() in SKIP_SUFFIXES:
            continue
        _copy_file(path, dst_dir / rel)
        count += 1
    return count


def _copy_asset_tree(
    src_dir: pathlib.Path,
    dst_dir: pathlib.Path,
    exclude_data_rules: bool,
) -> int:
    """Copy an asset tree, skipping bytecode/shortcuts and optional data rules."""
    count = 0
    if not src_dir.is_dir():
        return count
    for path in src_dir.rglob("*"):
        if not path.is_file():
            continue
        rel = path.relative_to(src_dir)
        if "__pycache__" in rel.parts:
            continue
        if path.suffix.lower() in SKIP_SUFFIXES:
            continue
        if exclude_data_rules and _is_data_excluded(rel):
            continue
        _copy_file(path, dst_dir / rel)
        count += 1
    return count


def stage() -> int:
    # 1) Clean previous staged source/asset outputs, but keep app_packages:
    #    that directory is populated separately by `pip install --target ...`
    #    and re-running staging must not wipe an existing install.
    for old_tree in (APP_DST, DST_ROOT / "agy_tavern"):
        if old_tree.exists():
            shutil.rmtree(old_tree)
    APP_DST.mkdir(parents=True, exist_ok=True)
    WEB_DST.mkdir(parents=True, exist_ok=True)
    DATA_DST.mkdir(parents=True, exist_ok=True)

    total = 0

    # 2) Top-level Python modules.
    for fname in ("web_ui.py", "tavern.py"):
        src = REPO_ROOT / fname
        if src.is_file():
            _copy_file(src, APP_DST / fname)
            total += 1
        else:
            print(f"warning: expected module missing: {src}", file=sys.stderr)

    # 3) core/ and routes/ package trees.
    for pkg in ("core", "routes"):
        total += _copy_module_tree(REPO_ROOT / pkg, APP_DST)

    # 4) iOS Python entrypoint.
    entry_src = IOS_DIR / "app" / "ios_entry.py"
    if entry_src.is_file():
        _copy_file(entry_src, APP_DST / "ios_entry.py")
        total += 1
    else:
        print(f"error: iOS entrypoint missing: {entry_src}", file=sys.stderr)
        return 2

    # 5) Bundled web assets.
    web_count = _copy_asset_tree(REPO_ROOT / "web", WEB_DST, exclude_data_rules=False)
    total += web_count

    # 6) Clean default data tree.
    data_count = _copy_asset_tree(REPO_ROOT / "data", DATA_DST, exclude_data_rules=True)
    total += data_count

    print("Stage complete.")
    print(f"  app modules: {APP_DST}")
    print(f"  web assets : {WEB_DST} ({web_count} files)")
    print(f"  data assets: {DATA_DST} ({data_count} files)")
    print(f"  total files: {total}")
    return 0


def main() -> int:
    try:
        return stage()
    except Exception:
        traceback.print_exc()
        return 1


if __name__ == "__main__":
    sys.exit(main())
