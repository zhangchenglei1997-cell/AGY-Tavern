#!/usr/bin/env python3
"""AGY-Tavern iOS 工程静态校验脚本（仅 Python 标准库）。

用法：
    python3 ios/scripts/check_ios_project.py [--repo PATH]

校验内容：
  - 关键文件 / 目录是否存在；
  - ios/project.yml 关键字段（名称、Bundle ID、部署目标、架构、运行时引用、
    资源目录、postBuild 脚本、构建开关、Info.plist / 桥接头 / sources）；
  - Info.plist（启动屏、ATS、本地网络说明、屏幕方向、文件共享）；
  - web/ 下 AgyAndroid.<method> 调用与 iOS 桥接垫片 / 原生桥的一致性；
  - AppDelegate 静态方向掩码、SceneDelegate 根控制器；
  - CI 工作流关键步骤；
  - requirements-ios.txt 固定版本；
  - PythonHost.h 类方法签名。

脚本只读仓库、不修改任何源码；可重复执行。存在任意 FAIL 时退出码为 1。
"""

from __future__ import annotations

import argparse
import plistlib
import re
import sys
from pathlib import Path
from typing import Any

# ---------------------------------------------------------------------------
# 常量定义
# ---------------------------------------------------------------------------

REQUIRED_FILES: list[tuple[str, str]] = [
    ("ios/project.yml", "XcodeGen 工程定义"),
    ("ios/AGYTavern/AGYTavernApp.swift", "App 入口"),
    ("ios/AGYTavern/Info.plist", "Info.plist"),
    ("ios/AGYTavern/AGYTavern-Bridging-Header.h", "Swift/ObjC 桥接头文件"),
    ("ios/AGYTavern/PythonRuntime.swift", "RuntimeManager 状态机"),
    ("ios/AGYTavern/PythonHost.h", "PythonHost ObjC 头文件"),
    ("ios/AGYTavern/PythonHost.m", "PythonHost ObjC 实现"),
    ("ios/AGYTavern/WebViewController.swift", "WKWebView 容器控制器"),
    ("ios/AGYTavern/AgyNativeBridge.swift", "原生能力桥"),
    ("ios/AGYTavern/AgyScriptShim.swift", "JS 桥方法垫片"),
    ("ios/app/ios_entry.py", "iOS Python 入口"),
    ("ios/scripts/stage_sources.py", "后端源码暂存脚本"),
    ("ios/scripts/build_ios_runtime.sh", "嵌入式 Python 运行时构建脚本"),
    ("ios/scripts/package_ipa.sh", "未签名 IPA 打包脚本"),
    ("ios/requirements-ios.txt", "内嵌 Python 依赖清单"),
    ("README_IOS.md", "iOS 中文文档"),
    (".github/workflows/build_ios_unsigned.yml", "iOS 未签名 IPA CI 工作流"),
]

REQUIRED_DIRS: list[tuple[str, str]] = [
    ("ios/AGYTavern/Assets.xcassets", "应用图标与资源目录（含 AppIcon）"),
]

# 期望打包的第三方纯 Python 包（固定版本）。
EXPECTED_REQUIREMENTS: dict[str, str] = {
    "beautifulsoup4": "4.12.3",
    "soupsieve": "2.6",
    "certifi": "2024.8.30",
}

# web/ 下 JS 桥调用对象名（Android 端为 window.AgyAndroid）。
BRIDGE_OBJECT = "AgyAndroid"

# ---------------------------------------------------------------------------
# 结果收集器
# ---------------------------------------------------------------------------


class Reporter:
    def __init__(self) -> None:
        self._pass: list[str] = []
        self._fail: list[str] = []
        self._warn: list[str] = []

    def pass_(self, msg: str) -> None:
        self._pass.append(msg)
        print(f"[PASS] {msg}")

    def fail(self, msg: str) -> None:
        self._fail.append(msg)
        print(f"[FAIL] {msg}")

    def warn(self, msg: str) -> None:
        self._warn.append(msg)
        print(f"[WARN] {msg}")

    @property
    def failed(self) -> bool:
        return bool(self._fail)

    def summary(self) -> str:
        return (
            f"{len(self._pass)} passed, {len(self._fail)} failed, "
            f"{len(self._warn)} warnings"
        )


# ---------------------------------------------------------------------------
# 通用辅助
# ---------------------------------------------------------------------------


def read_text(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return None


def find_files(root: Path, pattern: str) -> list[Path]:
    if not root.exists():
        return []
    return sorted(p for p in root.rglob(pattern) if p.is_file())


# ---------------------------------------------------------------------------
# 各检查项
# ---------------------------------------------------------------------------


def check_required_paths(repo: Path, rep: Reporter) -> None:
    """关键文件 / 目录存在性。"""
    for rel, desc in REQUIRED_FILES:
        p = repo / rel
        if p.is_file():
            rep.pass_(f"文件存在：{rel}（{desc}）")
        else:
            rep.fail(f"缺少关键文件：{rel}（{desc}）")

    for rel, desc in REQUIRED_DIRS:
        p = repo / rel
        if p.is_dir():
            rep.pass_(f"目录存在：{rel}（{desc}）")
        else:
            rep.fail(f"缺少关键目录：{rel}（{desc}）")


def check_project_yml(repo: Path, rep: Reporter) -> None:
    """project.yml 关键字段（文本 / 正则兜底，不强制依赖 PyYAML）。"""
    yml = repo / "ios" / "project.yml"
    text = read_text(yml)
    if text is None:
        rep.fail("无法读取 ios/project.yml，跳过工程字段检查")
        return

    def check(label: str, pattern: str, note: str = "") -> None:
        if re.search(pattern, text, re.MULTILINE):
            rep.pass_(f"project.yml {label}：{note}")
        else:
            rep.fail(f"project.yml 缺少 {label}（期望：{note}）")

    check("工程名", r"^\s*name:\s*[\"']?AGYTavern[\"']?\s*$", "AGYTavern")
    check("Bundle ID", r"com\.agytavern\.ios", "com.agytavern.ios")
    check("部署目标 iOS 15.0", r"15\.0", "iOS 15.0（任意引号写法均可）")
    if not re.search(r"deploymentTarget|iOS|ios", text):
        rep.fail("project.yml 未声明 deploymentTarget / iOS 部署目标")
    check("架构 arm64", r"arm64", "arm64")
    check("Python.xcframework 引用", r"Python\.xcframework", "嵌入式 Python 运行时")
    for rel in (
        r"AppResources/app",
        r"AppResources/app_packages",
        r"AppResources/agy_tavern",
    ):
        check(f"AppResources 资源路径 {rel}", rel, "AppResources 暂存目录")
    check("postBuildScripts", r"postBuildScripts", "构建后脚本段")
    check("运行时构建脚本", r"build_ios_runtime\.sh", "postBuild 调用 build_ios_runtime.sh")
    check(
        "runOnlyWhenInstalling: false",
        r"runOnlyWhenInstalling:\s*false",
        "仅安装时运行脚本",
    )
    check(
        "basedOnDependencyAnalysis: false",
        r"basedOnDependencyAnalysis:\s*false",
        "关闭依赖分析缓存判定",
    )
    check("Info.plist 路径", r"Info\.plist", "Info.plist 引用")
    check("桥接头文件", r"AGYTavern-Bridging-Header\.h", "Bridging-Header 引用")
    check("sources 包含 AGYTavern", r"AGYTavern", "sources 源目录")


def check_info_plist(repo: Path, rep: Reporter) -> None:
    """Info.plist 字段校验（plistlib 解析）。"""
    plist = repo / "ios" / "AGYTavern" / "Info.plist"
    if not plist.is_file():
        rep.fail("缺少 Info.plist，跳过 plist 字段检查")
        return

    try:
        data: dict[str, Any] = plistlib.loads(plist.read_bytes())
    except Exception as exc:  # noqa: BLE001 - plist 解析失败需兜底
        rep.fail(f"Info.plist 解析失败：{exc}")
        return

    # UILaunchScreen
    if "UILaunchScreen" in data:
        rep.pass_("Info.plist 包含 UILaunchScreen 启动屏声明")
    else:
        rep.fail("Info.plist 缺少 UILaunchScreen 启动屏声明")

    # NSAppTransportSecurity：允许本机回环 / 任意加载
    ats = data.get("NSAppTransportSecurity")
    if isinstance(ats, dict):
        arbitrary = ats.get("NSAllowsArbitraryLoads") is True
        exceptions = ats.get("NSExceptionDomains")
        local_ok = isinstance(exceptions, dict) and any(
            k in exceptions for k in ("localhost", "127.0.0.1")
        )
        if arbitrary or local_ok:
            rep.pass_("Info.plist ATS 允许本地回环加载（任意加载或本机例外域）")
        else:
            rep.fail("Info.plist ATS 未允许 localhost/127.0.0.1 本地加载")
    else:
        rep.fail("Info.plist 缺少 NSAppTransportSecurity 本地网络加载声明")

    # 本地网络用途说明
    lan = data.get("NSLocalNetworkUsageDescription")
    if isinstance(lan, str) and lan.strip():
        rep.pass_("Info.plist NSLocalNetworkUsageDescription 非空")
    else:
        rep.fail("Info.plist NSLocalNetworkUsageDescription 缺失或为空")

    # 屏幕方向
    orientations = [
        "UISupportedInterfaceOrientations",
        "UISupportedInterfaceOrientations~ipad",
    ]
    found_orient = [k for k in orientations if isinstance(data.get(k), list) and data[k]]
    if found_orient:
        rep.pass_(f"Info.plist 声明屏幕方向：{', '.join(found_orient)}")
    else:
        rep.fail("Info.plist 缺少 UISupportedInterfaceOrientations（iPhone/iPad）")

    # 文件共享
    if data.get("UIFileSharingEnabled") is True:
        rep.pass_("Info.plist UIFileSharingEnabled = true（文件 App 可访问 Documents）")
    else:
        rep.fail("Info.plist UIFileSharingEnabled 未开启或不为 true")

    if data.get("LSSupportsOpeningDocumentsInPlace") is True:
        rep.pass_("Info.plist LSSupportsOpeningDocumentsInPlace = true")
    else:
        rep.fail("Info.plist LSSupportsOpeningDocumentsInPlace 未开启或不为 true")


def extract_bridge_methods(repo: Path) -> set[str]:
    """扫描 web/ 下全部 JS / HTML，提取 AgyAndroid.<method> 方法名。"""
    methods: set[str] = set()
    web_dir = repo / "web"
    for f in find_files(web_dir, "*.js") + find_files(web_dir, "*.html"):
        text = read_text(f)
        if not text:
            continue
        for m in re.finditer(rf"{BRIDGE_OBJECT}\.([A-Za-z_]\w*)", text):
            methods.add(m.group(1))
    return methods


def check_bridge_consistency(repo: Path, rep: Reporter) -> None:
    """JS 桥调用方法必须在 iOS 垫片中出现；原生桥 / 控制器引用给 WARN。"""
    methods = extract_bridge_methods(repo)
    if not methods:
        rep.warn("web/ 未扫描到 AgyAndroid.* 桥调用，跳过一致性比对")
        return

    shim = repo / "ios" / "AGYTavern" / "AgyScriptShim.swift"
    bridge = repo / "ios" / "AGYTavern" / "AgyNativeBridge.swift"
    vc = repo / "ios" / "AGYTavern" / "WebViewController.swift"

    shim_text = read_text(shim) or ""
    bridge_text = (read_text(bridge) or "") + "\n" + (read_text(vc) or "")

    for method in sorted(methods):
        in_shim = re.search(rf"[\"\']?{re.escape(method)}[\"\']?\b", shim_text)
        if in_shim:
            rep.pass_(f"JS 桥方法 {method} 已在 AgyScriptShim.swift 中垫片")
        else:
            rep.fail(f"JS 桥方法 {method} 未在 AgyScriptShim.swift 中实现")

        if re.search(rf"[\"\']?{re.escape(method)}[\"\']?\b", bridge_text):
            rep.pass_(f"JS 桥方法 {method} 在原生桥 / 控制器中有引用")
        else:
            rep.warn(f"JS 桥方法 {method} 未在 AgyNativeBridge.swift / WebViewController.swift 中直接引用")


def check_app_delegate_scene(repo: Path, rep: Reporter) -> None:
    """AppDelegate 静态方向掩码 + SceneDelegate 根控制器。

    工程约定：AppDelegate 与 SceneDelegate 可能同处 ``AGYTavernApp.swift``，
    也可能拆分为 AppDelegate.swift / SceneDelegate.swift，全部纳入检索。
    """
    app_dir = repo / "ios" / "AGYTavern"

    delegate_files = (
        find_files(app_dir, "AppDelegate*.swift")
        + find_files(app_dir, "SceneDelegate*.swift")
        + find_files(app_dir, "AGYTavernApp.swift")
    )
    delegate_files = sorted({p for p in delegate_files})
    if delegate_files:
        text = "\n".join(read_text(p) or "" for p in delegate_files)
        if re.search(r"static\s+(var|let)\s+orientationMask", text):
            rep.pass_("AppDelegate 提供 static orientationMask 方向掩码")
        else:
            rep.fail("AppDelegate 缺少 static orientationMask 声明")
        if re.search(r"supportedInterfaceOrientationsFor", text):
            rep.pass_("AppDelegate 实现 supportedInterfaceOrientationsFor")
        else:
            rep.fail("AppDelegate 缺少 supportedInterfaceOrientationsFor 实现")
    else:
        rep.fail("未找到 AppDelegate.swift / AGYTavernApp.swift")

    scene_files = (
        find_files(app_dir, "SceneDelegate*.swift")
        + find_files(app_dir, "AGYTavernApp.swift")
    )
    scene_files = sorted({p for p in scene_files})
    if scene_files:
        text = "\n".join(read_text(p) or "" for p in scene_files)
        if re.search(r"WebViewController\s*\(", text):
            rep.pass_("SceneDelegate 根控制器为 WebViewController()")
        else:
            rep.fail("SceneDelegate 未实例化 WebViewController() 根控制器")
    else:
        rep.fail("未找到 SceneDelegate.swift / AGYTavernApp.swift")


def check_workflow(repo: Path, rep: Reporter) -> None:
    """GitHub Actions 工作流关键步骤。"""
    wf = repo / ".github" / "workflows" / "build_ios_unsigned.yml"
    text = read_text(wf)
    if text is None:
        rep.fail("无法读取 .github/workflows/build_ios_unsigned.yml，跳过工作流检查")
        return

    def check(label: str, pattern: str, note: str) -> None:
        if re.search(pattern, text):
            rep.pass_(f"工作流 {label}")
        else:
            rep.fail(f"工作流缺少 {label}（期望：{note}）")

    check("运行环境 macos-26", r"runs-on:\s*['\"]?macos-26['\"]?", "macos-26")
    check("手动触发 workflow_dispatch", r"workflow_dispatch", "Actions 手动触发")
    check("标签触发 v*", r"tags:\s*\n?\s*-\s*['\"]v\*['\"]", "push tags v*")
    check("setup-python 动作", r"actions/setup-python", "setup-python@v5")
    check("Python 3.11 版本", r"python-version:\s*['\"]3\.11['\"]", "python-version 3.11")
    check("stage_sources.py 步骤", r"stage_sources\.py", "暂存后端源码 / 资源")
    check("pip --target 安装", r"pip\s+install[^\n]*--target", "第三方包安装到 app_packages")
    check("app_packages 目录", r"app_packages", "pip --target 目标目录")
    check("Python-Apple-support 3.11-b16", r"Python-Apple-support[^\n]*3\.11-b16", "3.11-b16 xcframework")
    check("xcodegen 生成工程", r"xcodegen", "XcodeGen generate")
    check("xcodebuild 编译", r"xcodebuild", "未签名 Release 编译")
    check("未签名 CODE_SIGNING_ALLOWED=NO", r"CODE_SIGNING_ALLOWED=NO", "关闭代码签名")
    check("package_ipa.sh 打包", r"package_ipa\.sh", "打包未签名 IPA")
    check("upload-artifact 归档", r"actions/upload-artifact", "上传构建产物")
    check(
        "Release 附件 action-gh-release@v2",
        r"softprops/action-gh-release@v2",
        "标签发布附 IPA",
    )
    check(
        "标签发布条件",
        r"startsWith\(github\.ref,\s*['\"]refs/tags/v['\"]\)",
        "refs/tags/v 前缀标签",
    )


def check_requirements(repo: Path, rep: Reporter) -> None:
    """requirements-ios.txt 精确包含三个固定版本纯 Python 包。"""
    req = repo / "ios" / "requirements-ios.txt"
    text = read_text(req)
    if text is None:
        rep.fail("无法读取 ios/requirements-ios.txt，跳过依赖清单检查")
        return

    parsed: dict[str, str] = {}
    extras: list[str] = []
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^([A-Za-z0-9_.\-]+)\s*==\s*([^\s;]+)", line)
        if m:
            parsed[m.group(1).lower()] = m.group(2)
        else:
            extras.append(line)

    for name, version in EXPECTED_REQUIREMENTS.items():
        if name in parsed:
            if parsed[name] == version:
                rep.pass_(f"依赖 {name}=={version} 固定版本")
            else:
                rep.warn(f"依赖 {name} 版本为 {parsed[name]}，期望固定版本 {version}")
        else:
            rep.fail(f"依赖清单缺少固定包 {name}=={version}")

    for extra in extras:
        rep.fail(f"依赖清单出现预期外条目：{extra}")

    unknown = sorted(set(parsed) - set(EXPECTED_REQUIREMENTS))
    for name in unknown:
        rep.fail(f"依赖清单出现预期外包：{name}=={parsed[name]}")

    if not parsed and not extras:
        rep.fail("requirements-ios.txt 为空或全部为注释")


def check_python_host_header(repo: Path, rep: Reporter) -> None:
    """PythonHost.h 至少两个类方法（+ 号）声明。"""
    header = repo / "ios" / "AGYTavern" / "PythonHost.h"
    text = read_text(header)
    if text is None:
        rep.fail("无法读取 PythonHost.h，跳过类方法签名检查")
        return

    class_methods = re.findall(r"^\+\s*\([^)]*\)", text, re.MULTILINE)
    if len(class_methods) >= 2:
        rep.pass_(f"PythonHost.h 声明 {len(class_methods)} 个类方法（+ 号）")
    else:
        rep.fail(f"PythonHost.h 类方法不足 2 个（当前 {len(class_methods)}）")

    if re.search(r"start\w*[Ss]erver", text):
        rep.pass_("PythonHost.h 包含启动服务类方法")
    else:
        rep.fail("PythonHost.h 缺少启动服务类方法声明")

    if re.search(r"stop\w*[Ss]erver", text):
        rep.pass_("PythonHost.h 包含停止服务类方法")
    else:
        rep.fail("PythonHost.h 缺少停止服务类方法声明")


# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------


def main() -> int:
    parser = argparse.ArgumentParser(description="AGY-Tavern iOS 工程静态校验")
    parser.add_argument(
        "--repo",
        type=Path,
        default=None,
        help="仓库根目录（默认按脚本位置 parents[2] 解析）",
    )
    args = parser.parse_args()

    repo = args.repo.resolve() if args.repo else Path(__file__).resolve().parents[2]
    if not (repo / "ios").exists():
        print(f"[FAIL] 仓库根目录不含 ios/ 子目录：{repo}")
        return 1

    rep = Reporter()
    print(f"== 校验仓库：{repo} ==")

    check_required_paths(repo, rep)
    check_project_yml(repo, rep)
    check_info_plist(repo, rep)
    check_bridge_consistency(repo, rep)
    check_app_delegate_scene(repo, rep)
    check_workflow(repo, rep)
    check_requirements(repo, rep)
    check_python_host_header(repo, rep)

    print("-" * 60)
    print(f"汇总：{rep.summary()}")
    return 1 if rep.failed else 0


if __name__ == "__main__":
    sys.exit(main())
