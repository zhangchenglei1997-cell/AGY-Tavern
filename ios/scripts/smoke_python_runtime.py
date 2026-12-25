#!/usr/bin/env python3
"""AGY-Tavern iOS 嵌入式 Python 后端本地冒烟测试（仅 Python 标准库）。

用途：
  - 针对暂存资源 ``ios/AppResources/app`` + ``ios/AppResources/agy_tavern``
    在临时数据目录下启动本地 HTTP 服务；
  - 请求 ``/api/ping`` 与 ``/``，断言状态码 200（``/`` 跟随重定向后判定）；
  - 解析 ping JSON（如适用），最后调用 stop_server 回收。

约束：
  - 只使用标准库；socket 超时 5s；服务线程为 daemon，不会挂死进程；
  - 数据根目录使用系统临时目录，不向仓库写入任何数据；
  - 若 AppResources 尚未暂存，可自动调用 ``ios/scripts/stage_sources.py``；
    脚本缺失或依赖缺失时明确报错并以非 0 退出码结束。

退出码：
  0  冒烟通过（ping 与首页均可达 200）
  1  冒烟失败 / 资源缺失 / 依赖缺失 / 服务异常
"""

from __future__ import annotations

import argparse
import inspect
import json
import os
import socket
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

SOCKET_TIMEOUT_SEC = 5.0
BRIDGE_TIMEOUT_MSG = "请求超时（5s），可能是后端未就绪或服务挂起"


# ---------------------------------------------------------------------------
# 资源定位
# ---------------------------------------------------------------------------


def resolve_repo(cli_repo: Path | None) -> Path:
    if cli_repo is not None:
        return cli_repo.resolve()
    return Path(__file__).resolve().parents[2]


def locate_stage_script(repo: Path) -> Path | None:
    candidate = repo / "ios" / "scripts" / "stage_sources.py"
    return candidate if candidate.is_file() else None


def ensure_staged(repo: Path, rep: list[str]) -> tuple[Path, Path, Path]:
    """返回 (resource_root, app_dir, packages_dir)；未暂存时尝试自动暂存。

    ``resource_root`` 为只读资源根目录，其下含 ``app/``（Python 模块）、
    ``app_packages/``（第三方包）与 ``agy_tavern/``（web/ 默认数据种子），
    与 ``ios_entry.start_server(resource_path=...)`` 契约一致。
    """
    resource_root = repo / "ios" / "AppResources"
    app_dir = resource_root / "app"
    packages_dir = resource_root / "app_packages"
    seed_dir = resource_root / "agy_tavern"

    web_ui = app_dir / "web_ui.py"
    if web_ui.is_file():
        rep.append(f"已检测到暂存后端：{app_dir}")
        return resource_root, app_dir, packages_dir

    stage_script = locate_stage_script(repo)
    if stage_script is None:
        raise SystemExit(
            "[FAIL] AppResources 尚未暂存（缺少 "
            f"{app_dir / 'web_ui.py'}），且未找到 ios/scripts/stage_sources.py；"
            "请先由工作线 2 交付暂存脚本并执行暂存，再运行本冒烟测试。"
        )

    rep.append(f"AppResources 未暂存，自动调用：{stage_script}")
    proc = subprocess.run(
        [sys.executable, str(stage_script)],
        cwd=str(repo),
        capture_output=True,
        text=True,
        timeout=300,
    )
    if proc.stdout.strip():
        rep.append("stage_sources 输出：\n" + proc.stdout.strip())
    if proc.returncode != 0:
        raise SystemExit(
            "[FAIL] stage_sources.py 暂存失败（退出码 "
            f"{proc.returncode}）：\n{proc.stderr.strip() or proc.stdout.strip()}"
        )

    if not web_ui.is_file():
        raise SystemExit(
            "[FAIL] stage_sources.py 执行完成后仍未找到 "
            f"{web_ui}，暂存资源不完整。"
        )
    rep.append("暂存完成，继续冒烟。")
    return resource_root, app_dir, packages_dir


# ---------------------------------------------------------------------------
# 服务启动 / 停止（兼容签名）
# ---------------------------------------------------------------------------


def _call_start(entry: Any, data_root: str, resource_path: str) -> Any:
    """按 ios_entry 实际签名兼容调用 start_server，返回端口或服务对象。"""
    sig = inspect.signature(entry.start_server)
    params = list(sig.parameters.values())

    # 候选调用顺序：尽量贴合契约 start_server(data_root, resource_path, preferred_port=0)
    attempts: list[dict[str, Any]] = [
        {"data_root": data_root, "resource_path": resource_path, "preferred_port": 0},
        {"data_root": data_root, "resource_path": resource_path},
        {"data_root": data_root, "preferred_port": 0},
        {"data_root": data_root},
    ]

    last_err: Exception | None = None
    for kwargs in attempts:
        # 仅传入签名接受的参数
        accepted = {k: v for k, v in kwargs.items() if k in sig.parameters}
        try:
            return entry.start_server(**accepted)
        except TypeError as exc:
            last_err = exc
            continue
    raise RuntimeError(f"start_server 签名不兼容：{last_err}")


def extract_port(entry: Any, result: Any) -> int:
    if isinstance(result, int):
        return result
    if isinstance(result, dict) and isinstance(result.get("port"), int):
        return result["port"]
    for attr in ("port", "active_port"):
        val = getattr(result, attr, None)
        if isinstance(val, int) and val > 0:
            return val
    getter = getattr(entry, "get_active_port", None)
    if callable(getter):
        val = getter()
        if isinstance(val, int) and val > 0:
            return val
    raise RuntimeError("无法从 start_server 返回值解析监听端口")


def stop_server(entry: Any) -> None:
    stopper = getattr(entry, "stop_server", None)
    if callable(stopper):
        try:
            stopper()
        except Exception as exc:  # noqa: BLE001 - 停机失败仅记录
            print(f"[WARN] stop_server 调用异常：{exc}")


# ---------------------------------------------------------------------------
# HTTP 探针
# ---------------------------------------------------------------------------


def _opener() -> urllib.request.OpenerDirector:
    # 绕过系统代理，避免本地回环请求被代理拦截。
    return urllib.request.build_opener(urllib.request.ProxyHandler({}))


def probe(opener: urllib.request.OpenerDirector, url: str) -> tuple[int, bytes, str]:
    req = urllib.request.Request(url, method="GET")
    with opener.open(req, timeout=SOCKET_TIMEOUT_SEC) as resp:
        status = getattr(resp, "status", 200)
        body = resp.read()
        ctype = resp.headers.get("Content-Type", "")
    return status, body, ctype


# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------


def main() -> int:
    parser = argparse.ArgumentParser(description="AGY-Tavern iOS Python 后端冒烟测试")
    parser.add_argument("--repo", type=Path, default=None, help="仓库根目录")
    args = parser.parse_args()

    repo = resolve_repo(args.repo)
    if not (repo / "ios").exists():
        print(f"[FAIL] 仓库根目录不含 ios/：{repo}")
        return 1

    logs: list[str] = []
    try:
        resource_root, app_dir, packages_dir = ensure_staged(repo, logs)
    except SystemExit as exc:
        print(str(exc))
        return 1

    # 加入暂存资源路径（app 优先，app_packages 其次）
    for p in (app_dir, packages_dir):
        if p.is_dir() and str(p) not in sys.path:
            sys.path.insert(0, str(p))

    # 兼容 ios_entry.py 直接位于 ios/app 的情况
    entry_src = repo / "ios" / "app" / "ios_entry.py"
    if entry_src.is_file() and str(entry_src.parent) not in sys.path:
        sys.path.insert(0, str(entry_src.parent))

    socket.setdefaulttimeout(SOCKET_TIMEOUT_SEC)

    try:
        import ios_entry  # type: ignore[import-not-found]
    except ModuleNotFoundError as exc:
        print(f"[FAIL] 导入 ios_entry 失败：缺少模块 {exc.name or exc}")
        print("[HINT] 若为第三方依赖缺失，请先按 ios/requirements-ios.txt 安装到 app_packages。")
        return 1
    except ImportError as exc:
        print(f"[FAIL] 导入 ios_entry 失败：{exc}")
        return 1

    if not hasattr(ios_entry, "start_server"):
        print("[FAIL] ios_entry 未提供 start_server 入口")
        return 1

    data_root = Path(tempfile.mkdtemp(prefix="agy_tavern_smoke_"))
    port: int | None = None
    opener = _opener()
    failures: list[str] = []

    try:
        print(f"== 冒烟仓库：{repo} ==")
        for line in logs:
            print(f"[INFO] {line}")
        print(f"[INFO] 临时数据目录：{data_root}")

        try:
            result = _call_start(ios_entry, str(data_root), str(resource_root))
            port = extract_port(ios_entry, result)
            print(f"[PASS] 本地服务已启动，监听 127.0.0.1:{port}")
        except Exception as exc:  # noqa: BLE001 - 启动失败统一汇总
            failures.append(f"start_server 启动失败：{exc}")
            print(f"[FAIL] {failures[-1]}")
            return 1

        base = f"http://127.0.0.1:{port}"

        # 1) /api/ping
        try:
            status, body, ctype = probe(opener, f"{base}/api/ping")
            if status != 200:
                failures.append(f"/api/ping 状态码 {status}")
                print(f"[FAIL] /api/ping 状态码 {status}")
            else:
                payload: Any = None
                if "json" in ctype or body[:1] in (b"{", b"["):
                    try:
                        payload = json.loads(body.decode("utf-8"))
                    except json.JSONDecodeError:
                        payload = None
                if isinstance(payload, dict) and payload.get("ok") is False:
                    failures.append("/api/ping 返回 ok=false")
                    print("[FAIL] /api/ping 返回 ok=false")
                else:
                    tag = ""
                    if isinstance(payload, dict):
                        tag = f"（app={payload.get('app')}, version={payload.get('version')}）"
                    print(f"[PASS] GET /api/ping → 200{tag}")
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            failures.append(f"/api/ping 请求异常：{exc}")
            print(f"[FAIL] /api/ping {BRIDGE_TIMEOUT_MSG}：{exc}")

        # 2) / （跟随重定向；首页契约为 200）
        try:
            status, body, _ctype = probe(opener, f"{base}/")
            if status == 200:
                print("[PASS] GET / → 200（首页可达）")
            elif status in (301, 302, 303, 307, 308):
                failures.append(f"/ 返回重定向 {status}，未最终落到 200")
                print(f"[WARN] / 返回重定向 {status}（urllib 未跟随或目标不可达）")
            else:
                failures.append(f"/ 状态码 {status}")
                print(f"[FAIL] / 状态码 {status}")
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            failures.append(f"/ 请求异常：{exc}")
            print(f"[FAIL] / {BRIDGE_TIMEOUT_MSG}：{exc}")

    finally:
        stop_server(ios_entry)
        # 清理临时目录（尽力而为，不影响退出码）
        try:
            for root, dirs, files in os.walk(data_root):
                for f in files:
                    (Path(root) / f).unlink(missing_ok=True)
            for d in sorted(dirs, reverse=True):
                Path(root, d).rmdir()
            data_root.rmdir()
        except OSError:
            pass

    print("-" * 60)
    if failures:
        print(f"汇总：{len(failures)} 项失败")
        return 1
    print("汇总：冒烟通过（ping 与首页均返回 200）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
