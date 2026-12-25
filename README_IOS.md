# AGY-Tavern iOS 工程说明（XcodeGen + 嵌入式 BeeWare Python 3.11）

本目录是 AGY-Tavern 的 iOS 客户端工程，与仓库内已有的 **Android 版（Chaquopy APK）** 属于同一套产品的双端移植：

- **后端 100% 复用**：iOS 端不重写业务逻辑，仍然运行仓库根目录的纯 Python 后端（`web_ui.py`、`tavern.py`、`core/`、`routes/`、`web/`），通过嵌入式 Python 3.11 解释器在设备本地启动 HTTP 服务（默认优先 8765，被占用时向上扫描），WKWebView 加载 `http://127.0.0.1:<端口>/m`。
- **与 Android 版功能对齐**：角色卡 / 世界书 / 会话存档 / 阅读器 / 视觉小说工作台 / 原生 TTS / 局域网伴侣等能力随后端版本同步；两端共用同一套 Web 前端（`web/`），JS 侧通过桥接对象调用原生能力，iOS 桥接垫片与 Android 的 `AgyAndroid` 方法名一一对应。
- **产物形态**：CI 输出**未签名 IPA**（`AGY-Tavern_v0.8.2_iOS_unsigned.ipa`，打 `v*` 标签时按标签命名），需自行签名后安装到真机；工程不依赖任何已签名的企业证书。

> 基础信息：Bundle ID `com.agytavern.ios`；部署目标 iOS 15.0；架构 arm64（iPhone 真机）；工程由 XcodeGen 从 `ios/project.yml` 生成；`Python.xcframework`（Python-Apple-support 3.11-b16）由 CI 在构建时下载，不纳入源码仓库。

---

## 一、源码结构目录树

```
AGY-Tavern/
├── ios/
│   ├── project.yml                          # XcodeGen 工程定义（target / 配置 / 资源 / 构建脚本）
│   ├── AGYTavern/
│   │   ├── AGYTavernApp.swift               # App 入口（@main）；内含 AppDelegate（static orientationMask）与 SceneDelegate（根控制器 WebViewController()）
│   │   ├── Info.plist                       # 启动屏 / 本地网络 / 文件共享 / 屏幕方向等声明
│   │   ├── AGYTavern-Bridging-Header.h      # Swift ↔ ObjC 桥接头文件
│   │   ├── PythonRuntime.swift              # RuntimeManager.shared：idle / starting / ready(port) / failed(msg) 状态机
│   │   ├── PythonHost.h                      # ObjC 暴露给 Swift 的类方法声明（启动 / 停止 Python 服务）
│   │   ├── PythonHost.m                      # ObjC 实现：初始化 Python、启动本地 HTTP 服务、回收资源
│   │   ├── WebViewController.swift           # WKWebView 容器；加载 127.0.0.1 本地服务；注入原生桥
│   │   ├── AgyNativeBridge.swift            # 原生能力桥（TTS、文件保存、偏好、屏幕方向、远程主机等）
│   │   ├── AgyScriptShim.swift              # JS 桥垫片：对齐 Android window.AgyAndroid 的全部方法
│   │   └── Assets.xcassets/                  # 应用图标（AppIcon）与资源目录
│   ├── app/
│   │   └── ios_entry.py                     # iOS Python 入口：start_server(data_root, resource_path, preferred_port) / stop_server()
│   ├── scripts/
│   │   ├── stage_sources.py                  # 构建期把后端源码 / 前端 / 默认数据暂存到 AppResources
│   │   ├── build_ios_runtime.sh             # Xcode postBuild：调用 BeeWare install_python 安装标准库并处理 lib-dynload（不负责下载/ pip）
│   │   ├── package_ipa.sh                   # 打包未签名 IPA（Payload/ 结构 + 压缩）
│   │   ├── check_ios_project.py              # 工程静态校验（仅标准库，可重复执行，不改源码）
│   │   └── smoke_python_runtime.py           # 本地运行时冒烟：起服务、访问 /api/ping 与 /、停机
│   ├── requirements-ios.txt                  # iOS 内嵌 Python 第三方包固定版本清单
│   └── AppResources/                         # 构建期暂存产物（不提交源码）
│       ├── app/                              # web_ui.py / tavern.py / core/ / routes/ / ios_entry.py
│       ├── app_packages/                     # pip --target 安装的第三方纯 Python 包（不随 stage_sources.py 清理）
│       └── agy_tavern/                       # web/ 前端资源 + data/ 默认数据种子
└── .github/workflows/
    └── build_ios_unsigned.yml                # GitHub Actions：macos-15 构建未签名 IPA 并归档 / 发 Release
```

---

## 二、构建说明

### 2.1 本地构建（需 macOS + Xcode 15+，XcodeGen）

1. **安装工具链**（macOS）：
   - Xcode 15 或更新版本，命令行工具已就绪；
   - [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）；
   - Python 3.11（仅用于本地跑 `stage_sources.py` 与打包脚本，设备内运行的是嵌入式 Python）。
2. **暂存后端源码与资源**：

   ```bash
   python3 ios/scripts/stage_sources.py
   ```

   脚本把仓库根的 `web_ui.py`、`tavern.py`、`core/`、`routes/`、`ios/app/ios_entry.py` 复制到 `ios/AppResources/app/`，把 `web/` 与清理后的默认 `data/` 种子复制到 `ios/AppResources/agy_tavern/`；重跑不会删除已有的 `app_packages/`。
3. **安装第三方依赖**（CI 与本地均由这一步完成）：

   ```bash
   mkdir -p ios/AppResources/app_packages
   python3 -m pip install --target ios/AppResources/app_packages --no-compile -r ios/requirements-ios.txt
   ```

4. **下载并解压嵌入式 Python 运行时**（Python-Apple-support 3.11-b16）：

   ```bash
   curl -fL -o /tmp/Python-3.11-iOS-support.b16.tar.gz \
       https://github.com/beeware/Python-Apple-support/releases/download/3.11-b16/Python-3.11-iOS-support.b16.tar.gz
   tar -xzf /tmp/Python-3.11-iOS-support.b16.tar.gz -C ios
   ls ios/Python.xcframework/build/utils.sh
   ```

   压缩包根目录即为 `Python.xcframework/`。`ios/scripts/build_ios_runtime.sh` 不是下载脚本，而是由 Xcode 自动执行的 postBuild 脚本：它调用 `Python.xcframework/build/utils.sh` 的 `install_python "Python.xcframework"` 把标准库装进 `.app/python/lib` 并把 `lib-dynload/*.so` 转成 `.app/Frameworks/*.framework`；`app_packages` 保持为 bundle 资源，不迁移到 site-packages。
5. **生成 Xcode 工程并编译**：

   ```bash
   cd ios
   xcodegen generate
   xcodebuild -project AGYTavern.xcodeproj -scheme AGYTavern \
       -configuration Release -sdk iphoneos \
       -derivedDataPath build/DerivedData \
       ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
       CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
       build
   ```

   未签名产物位于 `ios/build/DerivedData/Build/Products/Release-iphoneos/AGYTavern.app`，随后用 `ios/scripts/package_ipa.sh` 打包为未签名 IPA。
6. **打包 IPA**：

   ```bash
   bash ios/scripts/package_ipa.sh
   ```

   脚本按 `Payload/AGYTavern.app` 结构压缩，输出形如 `AGY-Tavern_v0.8.2_iOS_unsigned.ipa` 的未签名包（可通过 `IOS_VERSION_TAG` 或第一个参数覆盖版本标签）。

> 本地排查可先跑静态校验：`python3 ios/scripts/check_ios_project.py`；再跑运行时冒烟：`python3 ios/scripts/smoke_python_runtime.py`。

### 2.2 CI 构建（GitHub Actions，无需本地 macOS）

工作流：`.github/workflows/build_ios_unsigned.yml`，运行环境 `macos-15`。

- **触发方式**：
  - 手动触发：仓库 → **Actions** → **Build iOS IPA (unsigned)** → **Run workflow**；
  - 打标签：推送 `v*` 格式标签（如 `v0.8.2`）时自动构建并把 IPA 附到对应 Release。
- **主要步骤**（与工作流文件一一对应）：
  1. 检出代码；`actions/setup-python@v5` 准备 Python 3.11；
  2. 运行 `stage_sources.py` 暂存后端源码 / 前端 / 数据种子；
  3. `pip install --target .../app_packages -r ios/requirements-ios.txt` 安装第三方包；
  4. 下载 Python-Apple-support **3.11-b16** 的 `Python.xcframework`；
  5. `xcodegen generate` 生成工程；`xcodebuild` 以 `CODE_SIGNING_ALLOWED=NO` 编译未签名 Release；
  6. `package_ipa.sh` 打包未签名 IPA；
  7. `actions/upload-artifact` 上传构建产物；标签推送时通过 `softprops/action-gh-release@v2` 附到 Release（条件：`startsWith(github.ref, 'refs/tags/v')`）。
- **产物命名**：手动构建且未填写版本时默认为 `AGY-Tavern_v0.8.2_iOS_unsigned.ipa`；标签发布时保留标签名（如 `v0.8.2` → `AGY-Tavern_v0.8.2_iOS_unsigned.ipa`）。

---

## 三、未签名 IPA 安装（自签）说明

CI 产出的是**未签名 IPA**，iOS 不允许直接侧载未签名应用，必须先完成本地签名。以下三种方式按适用场景选择：

### 3.1 Sideloadly（Windows / macOS，推荐新手）

- **原理**：用你自己的 Apple ID 生成临时签名证书，在电脑端把 IPA 重签名后安装到联机 iPhone / iPad。
- **准备**：一台 Windows 或 macOS 电脑、iTunes（或 Apple 设备驱动）、数据线、你的 Apple ID（免费账号即可）。
- **步骤**：
  1. 手机连电脑，信任电脑；
  2. Sideloadly 中拖入未签名 IPA，填入 Apple ID；
  3. 点击 Start，等待重签名与安装完成；
  4. 首次安装后在 **设置 → 通用 → VPN 与设备管理** 中信任对应开发者描述文件。
- **限制**：免费 Apple ID 签名的应用 **7 天后过期**，到期需重新连接电脑用 Sideloadly 签名安装；一台免费账号同时签名的应用数量有限。

### 3.2 AltStore（AltServer，后台自动续期）

- **原理**：电脑端运行 AltServer，手机端安装 AltStore；同一 Wi-Fi 下 AltServer 每 7 天自动为已安装应用刷新签名，减少重签操作。
- **准备**：Windows / macOS 电脑、AltServer、iPhone / iPad 与电脑处于同一局域网；Apple ID。
- **步骤**：
  1. 安装并启动 AltServer，手机连电脑（或同一 Wi-Fi）；
  2. 在 AltStore 内选择本机未签名 IPA 完成安装；
  3. 在 **设置 → 通用 → VPN 与设备管理** 信任描述文件；
  4. 保持 AltServer 运行、设备与电脑同网，系统会在签名到期前自动续期。
- **限制**：免费账号签名仍为 **7 天有效期**，只是续期由 AltServer 自动完成；断网或长期不开 AltServer 时应用会过期。

### 3.3 TrollStore（仅指定系统版本，免签常驻）

- **原理**：利用特定 iOS 版本上的持久化签名漏洞，把应用注册为永久受信任安装，**无需 7 天重签**，也不依赖电脑端续期。
- **适用范围**：仅支持存在对应 TrollStore 安装漏洞的 iOS / iPadOS 版本（具体可安装版本以 TrollStore 官方最新支持列表为准，常见覆盖部分 iOS 15～17 早期版本）；**最新系统版本通常不支持**。
- **注意**：TrollStore 安装方式随系统版本变化，请先核对你的设备与系统版本是否在支持范围内；不支持的设备请回到 Sideloadly / AltStore 方案。

### 3.4 签名账号与证书对比

| 项目 | 免费 Apple ID | 付费开发者证书（$99/年） |
| --- | --- | --- |
| 费用 | 0 元 | 约 $99 / 年 |
| 签名有效期 | 7 天，到期需重签 | 证书有效期 1 年 |
| 安装方式 | Sideloadly / AltStore 本地侧载 | 同上，另支持 **TestFlight** 与 **Ad Hoc** 设备授权安装 |
| 适用场景 | 个人临时试用、自购设备体验 | 长期使用、内测分发、多设备安装 |

> 本工程 CI 默认不使用付费证书；如需 TestFlight 长期分发，需在 Apple Developer 后台配置证书与 Provisioning Profile，并在 Xcode 工程中接入签名设置。

---

## 四、数据存储、备份与远程伴侣

### 4.1 本地数据位置

- 应用所有存档、API Key、角色卡、世界书、小说、预设、会话记录等保存在应用私有目录：
  `Documents/agy_tavern_home/`（即 iOS 沙盒的 `Documents/agy_tavern_home/`）。
- 覆盖安装新版本 IPA 不会清空该目录；卸载应用会一并删除沙盒数据，卸载前请先备份。
- `Info.plist` 已开启 **UIFileSharingEnabled**（`LSSupportsOpeningDocumentsInPlace` 同步开启）：在手机自带的 **「文件」App** 中可以进入本应用的 Documents 目录，直接查看、导出或导入 `agy_tavern_home` 内的文件。

### 4.2 导出 / 导入备份

- **导出**：「文件」App → 本应用目录 → 复制 `agy_tavern_home` 到 iCloud / 电脑 / 其他 App；也可在应用内使用内置打包导出功能生成压缩包后再经系统分享面板保存。
- **导入**：把备份好的 `agy_tavern_home`（或角色卡 / 世界书 / 小说等单文件）放回应用 Documents 对应目录，重启应用后生效。
- **跨端迁移**：可把 Android / PC 端备份的角色卡、世界书、会话存档按目录结构放回 `agy_tavern_home`，再在 iOS 端导入核对。

### 4.3 本地服务与远程伴侣

- 应用启动后，嵌入式 Python 在 **`127.0.0.1`** 上监听本机端口（优先 `8765`，被占用时依次向上扫描），WKWebView 只访问本机回环地址，不对外暴露端口。
- **局域网伴侣**：与 Android 版一致，后端支持开启局域网伴侣模式，同一 Wi-Fi 下其他设备可通过配对 PIN 访问；iOS 端作为被访问端时，需在系统弹窗中允许本地网络权限。
- **Tailscale / 内网穿透远程伴侣**：如需在外网访问本机实例，可在同一 Tailscale 虚拟网络（或其他内网穿透通道）下配置远程主机地址；iOS 桥接垫片提供远程主机地址的读取 / 保存与切回本地模式方法。选择远程伴侣后，页面会加载电脑端 `/m` 地址；本机 Python 引擎仍会在后台启动作为回退，只是网页界面不再使用它。

---

## 五、已知限制

- **无后台常驻**：iOS 系统限制，应用退到后台后本地 Python 服务会被挂起；切回前台后恢复。Android 版的前台保活服务在 iOS 上没有对应机制。
- **音频与文件选择差异**：iOS 的音频播放、系统文件选择器、相册 / 麦克风权限与 Android 行为不同；部分文件导入走系统文档选择器，批量操作体验与安卓端存在差异。
- **TTS 依赖系统语音**：原生朗读使用 iOS 系统语音（AVSpeechSynthesizer 体系），可用音色、语速与 Android 端不同；在线 Edge / HTTP TTS 仍走后端网络请求。
- **未签名需重签**：CI 产物为未签名 IPA，免费账号 7 天过期需重签；重装 / 升级前注意备份 `agy_tavern_home`。
- **不上架 App Store**：本工程不包含 App Store 发布所需的签名、审核与沙盒合规配置，当前形态仅用于个人侧载与内测分发。
- **内嵌 Python 包有限**：iOS 端仅打包 `requirements-ios.txt` 中的纯 Python 包（当前为 `beautifulsoup4`、`soupsieve`、`certifi` 固定版本）；依赖原生编译扩展、数据库驱动或重型第三方库的功能在 iOS 端不可用，后端未命中这些包时会走标准库兜底逻辑。
- **首次启动播种耗时**：首次启动需要解压 / 播种默认数据与资源，冷启动耗时略长；后续启动会刷新静态 `web/` 文件但保留 `data/`，速度明显提升。
- **不支持应用内热更新**：iOS 安装包内的 Python 代码为只读，设置页的“一键无损更新 / 源码还原”在 iOS 端已禁用；要升级版本，请重新下载新版 IPA 并自签覆盖安装，`Documents/agy_tavern_home/data` 中的存档会自动保留。
- **不包含 Android 专有外设/后台能力**：不依赖外部可执行文件的在线 AI 对话、网页阅读、TTS 等功能可用；需要在本机派生 `agy` CLI、Node、ComfyUI、本地 GPT-SoVITS 等桌面外部进程的功能，iOS 不支持直接启动（可改为连接电脑端远程伴侣完成）。依赖 Android 离屏 WebView/V8 的高级 Legado 书源 JS 规则求值在 iOS 端未实现，普通联网书源与内置阅读不受影响。

---

## 六、常见问题（FAQ）

**Q1：在 Actions 里没看到 iOS 工作流？**
A：确认 `.github/workflows/build_ios_unsigned.yml` 已提交到仓库；手动触发入口在仓库 **Actions** 页左侧列表，选择 **Build iOS IPA (unsigned)** 后点 **Run workflow**。

**Q2：IPA 安装后打开白屏 / 一直加载？**
A：先确认设备系统 ≥ iOS 15.0；查看是否在 **设置 → 隐私与安全性 → 本地网络** 中允许本应用。若仍白屏，重新跑 `smoke_python_runtime.py` 核对后端能否在本地正常起服务；iOS 端首次播种耗时较长，可稍等片刻再观察。

**Q3：签名过期打不开应用怎么办？**
A：免费 Apple ID 签名 7 天有效。用 Sideloadly 重新签名安装，或保持 AltServer 在线自动续期；数据保留在 `Documents/agy_tavern_home`，重签不会清空。

**Q4：能在 App Store 上架吗？**
A：当前未签名 IPA 形态不适合直接上架；需要付费开发者账号、正式证书与 TestFlight / Ad Hoc 配置，并补齐审核合规项后另行评估。

**Q5：存档怎么从安卓 / 电脑迁过来？**
A：在旧端导出备份压缩包或角色卡 / 世界书单文件，经「文件」App 放回 iOS 应用 Documents 的 `agy_tavern_home` 对应目录，重启应用后在导入界面核对。

**Q6：iOS 端为什么部分小说解析 / 联网功能不可用？**
A：内嵌 Python 只打包了固定的三个纯 Python 包；依赖编译扩展或重型第三方库的能力在 iOS 端不可用，后端会自动走标准库兜底。

**Q7：可以连电脑上跑的 AGY-Tavern 后端吗？**
A：可以。在应用内切换远程伴侣模式并填写电脑端主机地址（同局域网或 Tailscale 等虚拟内网）；页面会加载电脑端服务，本机引擎仅作为回退保留。

**Q8：`check_ios_project.py` 报某些文件 FAIL，但工程还在开发中？**
A：校验脚本只读本仓库、可重复执行。其他工作线并发交付时，缺失文件会先报 FAIL；全部文件落库后重跑 `python3 ios/scripts/check_ios_project.py` 即可，任意 FAIL 时退出码为 1，PASS / FAIL / WARN 逐条列在输出末尾汇总。
