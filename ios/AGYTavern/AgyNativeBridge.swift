//
//  AgyNativeBridge.swift
//  AGY-Tavern
//
//  Native counterpart of the `window.AgyAndroid` shim. Handles:
//   * synchronous prompts routed from WebViewController.handleSyncPrompt
//   * asynchronous messages posted through the `agy` WKWebView message handler
//
//  All UI / orientation / status-bar mutations hop to the main thread.
//

import AVFoundation
import Foundation
import UIKit
import WebKit

final class AgyNativeBridge: NSObject, WKScriptMessageHandler {

    weak var webView: WKWebView?
    weak var viewController: WebViewController?
    private weak var runtime: RuntimeManager?
    private let localPortProvider: () -> Int?

    // MARK: - Orientation / bar state
    private var readerOrientationMode: String = "auto"
    private var isVnFullscreen: Bool = false
    private var isImmersiveStatusBar: Bool = false
    private var systemBarBgHex: String = "#0E1018"
    private var systemBarIsLight: Bool = false

    // MARK: - Remote companion host
    private static let remoteHostKey = "remote_host_url"
    private var activeRemoteUrl: String = ""
    private let remoteDefaults = UserDefaults.standard

    /// Host of the currently active remote companion, if any (loopback excluded).
    var activeRemoteHost: String {
        URL(string: activeRemoteUrl)?.host ?? ""
    }

    // MARK: - Native TTS
    private let synthesizer = AVSpeechSynthesizer()
    private var ttsInitStarted: Bool = false
    private var ttsReady: Bool = false
    private var ttsInitFailed: Bool = false
    private var currentUtteranceId: String = ""
    /// Maps each live AVSpeechUtterance to the JS utterance id that started it,
    /// so cancelling an old segment cannot be mistaken for the new segment finishing.
    private var utteranceIds: [ObjectIdentifier: String] = [:]

    init(webView: WKWebView?,
         runtime: RuntimeManager?,
         localPortProvider: @escaping () -> Int?) {
        self.webView = webView
        self.runtime = runtime
        self.localPortProvider = localPortProvider
        super.init()
    }

    // MARK: - Entry: synchronous prompt (from WKUIDelegate panel)

    /// Answer a `__AGY_NATIVE__` prompt. The JSON payload is
    /// `{ "method": "<name>", "args": [ ... ] }`; the returned string is
    /// handed back to the JS prompt caller.
    func handleSyncPrompt(jsonString: String) -> String {
        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = obj["method"] as? String else {
            return ""
        }
        let args = (obj["args"] as? [Any]) ?? []
        let value = syncDispatch(method: method, args: args)
        return Self.stringify(value)
    }

    private static func stringify(_ value: Any?) -> String {
        guard let value = value else { return "" }
        switch value {
        case let b as Bool: return b ? "true" : "false"
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return "\(value)"
        }
    }

    // MARK: - Entry: asynchronous WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let method = body["method"] as? String else { return }
        let args = (body["args"] as? [Any]) ?? []
        switch method {
        case "speakNativeTts":
            speakNativeTts(text: stringArg(args, 0),
                            voiceName: stringArg(args, 1),
                            rate: floatArg(args, 2),
                            utteranceId: stringArg(args, 3))
        case "saveBase64File":
            handleSaveBase64(filename: stringArg(args, 0),
                             mimeType: stringArg(args, 1),
                             base64: stringArg(args, 2))
        case "setRemoteHostUrl":
            handleSetRemoteHost(stringArg(args, 0))
        default:
            break
        }
    }

    // MARK: - Synchronous dispatch

    private func syncDispatch(method: String, args: [Any]) -> Any? {
        switch method {
        case "setFullscreenLandscape":
            let enabled = boolArg(args, 0)
            DispatchQueue.main.async { self.applyFullscreenLandscape(enabled) }
            return nil

        case "setScreenOrientation":
            let mode = stringArg(args, 0)
            DispatchQueue.main.async { self.applyReaderOrientation(mode) }
            return true

        case "getScreenOrientation":
            return readerOrientationMode

        case "getNativeTtsStatus":
            return ttsStatus()

        case "retryNativeTts":
            retryTts()
            return true

        case "setSystemBarStyle":
            let hex = stringArg(args, 0)
            let light = boolArg(args, 1)
            DispatchQueue.main.async { self.applySystemBarStyle(bgHex: hex, isLight: light) }
            return nil

        case "setImmersiveStatusBar":
            let hidden = boolArg(args, 0)
            DispatchQueue.main.async { self.applyImmersive(hidden) }
            return nil

        case "getSharedPref":
            return getPref(stringArg(args, 0))

        case "setSharedPref":
            return setPref(stringArg(args, 0), value: stringArg(args, 1))

        case "isNativeTtsAvailable":
            ensureTtsStarted()
            return ttsReady

        case "getNativeTtsVoices":
            ensureTtsStarted()
            return voicesJSON()

        case "stopNativeTts":
            stopTts()
            return true

        case "openSystemTtsSettings":
            openSystemTtsSettings()
            return true

        case "getRemoteHostUrl":
            return activeRemoteUrl.isEmpty ? savedRemoteUrl() : activeRemoteUrl

        case "switchToLocalMode":
            return switchToLocalMode()

        case "setRemoteHostUrl":
            let raw = stringArg(args, 0)
            guard normalizeCompanionUrl(raw) != nil else { return false }
            handleSetRemoteHost(raw)
            return true

        default:
            return nil
        }
    }

    // MARK: - Orientation

    private func applyReaderOrientation(_ mode: String) {
        let m = mode.lowercased().trimmingCharacters(in: .whitespaces)
        readerOrientationMode = (m == "portrait" || m == "landscape") ? m : "auto"
        guard !isVnFullscreen else { return }
        applyOrientationMask()
    }

    private func applyFullscreenLandscape(_ enabled: Bool) {
        isVnFullscreen = enabled
        applyOrientationMask()
        viewController?.setNeedsStatusBarAppearanceUpdate()
    }

    private func applyOrientationMask() {
        var mask: UIInterfaceOrientationMask
        if isVnFullscreen {
            mask = .landscape
        } else {
            switch readerOrientationMode {
            case "portrait": mask = .portrait
            case "landscape": mask = .landscape
            default: mask = .allButUpsideDown
            }
        }
        DispatchQueue.main.async {
            AppDelegate.orientationMask = mask
            if #available(iOS 16.0, *) {
                self.viewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                if let scene = self.viewController?.view.window?.windowScene {
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
                }
            }
        }
    }

    // MARK: - System bar style / immersive status bar

    private func applySystemBarStyle(bgHex: String, isLightBg: Bool) {
        let parsed = Self.parseHexColor(bgHex)
        systemBarBgHex = bgHex.trimmingCharacters(in: .whitespacesAndNewlines)
        systemBarIsLight = isLightBg
        let color = parsed ?? UIColor(red: 0x0E / 255, green: 0x10 / 255,
                                       blue: 0x18 / 255, alpha: 1)
        webView?.backgroundColor = color
        webView?.window?.backgroundColor = color
        webView?.overrideUserInterfaceStyle = isLightBg ? .light : .dark
        viewController?.setNeedsStatusBarAppearanceUpdate()
    }

    private func applyImmersive(_ hidden: Bool) {
        isImmersiveStatusBar = hidden
        viewController?.setNeedsStatusBarAppearanceUpdate()
    }

    /// Current status-bar appearance, consumed by WebViewController.
    var prefersStatusBarHidden: Bool { isImmersiveStatusBar || isVnFullscreen }
    var preferredStatusBarStyle: UIStatusBarStyle {
        systemBarIsLight ? .darkContent : .lightContent
    }

    static func parseHexColor(_ hex: String) -> UIColor? {
        let raw = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard let value = UInt32(raw, radix: 16) else { return nil }
        switch raw.count {
        case 3:
            let r = CGFloat((value >> 8) & 0xF) / 15.0
            let g = CGFloat((value >> 4) & 0xF) / 15.0
            let b = CGFloat(value & 0xF) / 15.0
            return UIColor(red: r, green: g, blue: b, alpha: 1)
        case 6:
            return UIColor(red: CGFloat((value >> 16) & 0xFF) / 255,
                           green: CGFloat((value >> 8) & 0xFF) / 255,
                           blue: CGFloat(value & 0xFF) / 255,
                           alpha: 1)
        case 8:
            return UIColor(red: CGFloat((value >> 24) & 0xFF) / 255,
                           green: CGFloat((value >> 16) & 0xFF) / 255,
                           blue: CGFloat((value >> 8) & 0xFF) / 255,
                           alpha: CGFloat(value & 0xFF) / 255)
        default:
            return nil
        }
    }

    // MARK: - Shared preferences

    private static let allowedPrefixes = ["agy_reader_", "agy_tavern_", "agy_m_"]

    private func isAllowedPrefKey(_ key: String) -> Bool {
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, k.count <= 64 else { return false }
        return Self.allowedPrefixes.contains { k.hasPrefix($0) }
    }

    private func getPref(_ key: String) -> String {
        guard isAllowedPrefKey(key) else { return "" }
        return remoteDefaults.string(forKey: key) ?? ""
    }

    private func setPref(_ key: String, value: String) -> Bool {
        guard isAllowedPrefKey(key) else { return false }
        remoteDefaults.set(value, forKey: key)
        return true
    }

    // MARK: - Native TTS

    private func ensureTtsStarted() {
        guard !ttsInitStarted else { return }
        ttsInitStarted = true
        ttsInitFailed = false
        synthesizer.delegate = self
        // AVSpeechSynthesizer is available immediately after construction.
        ttsReady = true
        dispatchTtsEvent("ready", id: "", error: "")
    }

    private func ttsStatus() -> String {
        if !ttsInitStarted {
            ensureTtsStarted()
        }
        if ttsInitFailed { return "failed" }
        return ttsReady ? "ready" : "initializing"
    }

    private func retryTts() {
        synthesizer.stopSpeaking(at: .immediate)
        ttsInitStarted = false
        ttsReady = false
        ttsInitFailed = false
        ensureTtsStarted()
    }

    private func stopTts() {
        synthesizer.stopSpeaking(at: .immediate)
    }

    private func speakNativeTts(text: String, voiceName: String, rate: Float, utteranceId: String) {
        ensureTtsStarted()
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ttsReady, !clean.isEmpty else {
            dispatchTtsEvent("error", id: utteranceId, error: "朗读内容为空")
            return
        }
        let utterance = AVSpeechUtterance(string: clean)
        let clampedRate = min(max(rate, 0.5), 2.5)
        // Map Android-style 0.5..2.5 (1.0 normal) onto iOS 0.0...1.0 range.
        let mapped = min(max(Float(0.5) * (clampedRate / 1.05), 0.0), 1.0)
        utterance.rate = mapped
        utterance.pitchMultiplier = 1.0

        if !voiceName.isEmpty {
            let matched = AVSpeechSynthesisVoice.speechVoices().first {
                $0.identifier == voiceName || $0.name == voiceName
            }
            utterance.voice = matched
        }
        utteranceIds[ObjectIdentifier(utterance)] = utteranceId
        currentUtteranceId = utteranceId
        // stopSpeaking fires didCancel for the *old* utterance; the id map keeps
        // that callback associated with the previous JS utterance id.
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
    }

    private func voicesJSON() -> String {
        var obj: [String: Any] = ["ok": false, "ready": ttsReady, "engine": "AVSpeechSynthesizer", "voices": []]
        guard ttsReady else { return Self.jsonString(obj) }
        let voices = AVSpeechSynthesisVoice.speechVoices()
        let sorted = voices.sorted { lhs, rhs in
            func localeRank(_ v: AVSpeechSynthesisVoice) -> Int {
                let tag = v.language.lowercased()
                if tag.hasPrefix("zh-cn") || tag == "zh" { return 0 }
                if tag.hasPrefix("zh") { return 1 }
                return 5
            }
            if localeRank(lhs) != localeRank(rhs) { return localeRank(lhs) < localeRank(rhs) }
            if lhs.quality.rawValue != rhs.quality.rawValue { return lhs.quality.rawValue > rhs.quality.rawValue }
            return lhs.name < rhs.name
        }
        var items: [[String: Any]] = []
        for v in sorted.prefix(120) {
            let displayLocale = Locale.current.localizedString(forIdentifier: v.language) ?? v.language
            items.append([
                "name": v.name.isEmpty ? v.identifier : v.name,
                "locale": v.language,
                "displayLocale": displayLocale,
                "quality": v.quality.rawValue,
                "latency": 0,
                "networkRequired": false
            ])
        }
        obj = ["ok": true, "ready": true, "engine": "AVSpeechSynthesizer", "voices": items]
        return Self.jsonString(obj)
    }

    private static func jsonString(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }

    private func dispatchTtsEvent(_ event: String, id: String, error: String) {
        let payload: [String: Any] = ["event": event, "id": id, "error": error]
        DispatchQueue.main.async {
            guard let webView = self.webView else { return }
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let json = String(data: data, encoding: .utf8) else { return }
            webView.evaluateJavaScript(
                "if(typeof window.__agyNativeTtsEvent==='function'){window.__agyNativeTtsEvent(\(json));}",
                completionHandler: nil)
        }
    }

    // MARK: - System TTS settings

    private func openSystemTtsSettings() {
        DispatchQueue.main.async {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        }
    }

    // MARK: - Remote companion host

    private func savedRemoteUrl() -> String {
        remoteDefaults.string(forKey: Self.remoteHostKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func saveRemoteUrl(_ url: String) {
        remoteDefaults.set(url, forKey: Self.remoteHostKey)
    }

    private func clearRemoteUrl() {
        remoteDefaults.removeObject(forKey: Self.remoteHostKey)
    }

    private static func isAllowedHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "127.0.0.1" || h == "localhost" || h == "::1" || h == "0.0.0.0" { return true }
        if h.hasSuffix(".local") { return true }
        let parts = h.split(separator: ".").map(String.init)
        guard parts.count == 4,
              let a = Int(parts[0]), let b = Int(parts[1]),
              let c = Int(parts[2]), let d = Int(parts[3]),
              (0...255).contains(a), (0...255).contains(b),
              (0...255).contains(c), (0...255).contains(d) else { return false }
        if a == 10 { return true }
        if a == 192 && b == 168 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 100 && (64...127).contains(b) { return true } // Tailscale CGNAT
        return false
    }

    private func normalizeCompanionUrl(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased() else { return nil }
        guard scheme == "http" || scheme == "https" else { return nil }
        guard Self.isAllowedHost(host) else { return nil }
        return trimmed
    }

    private func pingReachable(_ base: String, completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: base),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            completion(false); return
        }
        components.path = "/api/ping"
        guard let probe = components.url else { completion(false); return }
        var request = URLRequest(url: probe)
        request.timeoutInterval = 1.4
        URLSession.shared.dataTask(with: request) { _, response, _ in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            completion(code == 200 || code == 401)
        }.resume()
    }

    private func handleSetRemoteHost(_ raw: String) {
        guard let normalized = normalizeCompanionUrl(raw) else {
            showToast("地址不合法，仅允许局域网私有 IP 或 Tailscale (100.x) 地址")
            return
        }
        saveRemoteUrl(normalized)
        pingReachable(normalized) { reachable in
            DispatchQueue.main.async {
                if reachable {
                    self.activeRemoteUrl = normalized
                    self.loadURLString(normalized)
                    self.showToast("🚀 正在连接电脑端：\(normalized)")
                } else {
                    self.clearRemoteUrl()
                    self.activeRemoteUrl = ""
                    self.loadLocalURL()
                    self.showToast("电脑伴侣暂未在线，已保持本机模式")
                }
            }
        }
    }

    private func switchToLocalMode() -> Bool {
        clearRemoteUrl()
        activeRemoteUrl = ""
        DispatchQueue.main.async {
            if let port = self.localPortProvider(), port > 0 {
                self.loadLocalURL(port: port)
                self.showToast("📱 已切回手机本机引擎")
            } else {
                self.runtime?.startIfNeeded()
                self.showToast("正在启动手机本机引擎…")
            }
        }
        return true
    }

    /// Initial destination chosen when the local runtime becomes ready.
    /// Probes the saved remote host once; falls back to local when unreachable.
    func loadInitialDestination(in webView: WKWebView, runtimePort: Int) {
        if let saved = normalizeCompanionUrl(savedRemoteUrl()) {
            pingReachable(saved) { reachable in
                DispatchQueue.main.async {
                    if reachable {
                        self.activeRemoteUrl = saved
                        self.loadURLString(saved)
                    } else {
                        self.activeRemoteUrl = ""
                        self.loadLocalURL(port: runtimePort)
                    }
                }
            }
        } else {
            activeRemoteUrl = ""
            loadLocalURL(port: runtimePort)
        }
    }

    private func loadLocalURL(port: Int) {
        guard port > 0 else { return }
        loadURLString("http://127.0.0.1:\(port)/m")
    }

    private func loadLocalURL() {
        if let port = localPortProvider(), port > 0 {
            loadLocalURL(port: port)
        }
    }

    private func loadURLString(_ string: String) {
        guard let url = URL(string: string) else { return }
        webView?.load(URLRequest(url: url))
    }

    // MARK: - Base64 file export

    private func handleSaveBase64(filename: String, mimeType: String, base64: String) {
        DispatchQueue.global(qos: .utility).async {
            do {
                let raw = base64.trimmingCharacters(in: .whitespacesAndNewlines)
                let payload: String
                if raw.lowercased().hasPrefix("data:") {
                    if let comma = raw.firstIndex(of: ",") {
                        payload = String(raw[raw.index(after: comma)...])
                    } else {
                        payload = raw
                    }
                } else {
                    payload = raw
                }
                guard let data = Data(base64Encoded: payload) else {
                    throw NSError(domain: "AgyNativeBridge", code: -1,
                                  userInfo: [NSLocalizedDescriptionKey: "base64 解码失败"])
                }
                let safeName = Self.sanitizeFilename(filename.isEmpty ? "AGY-Tavern_export.bin" : filename)
                let dir = try Self.agyDocumentsDirectory()
                let target = self.pickUniqueFile(dir, safeName)
                try data.write(to: target)
                DispatchQueue.main.async {
                    self.showToast("✅ 已保存到 \(target.lastPathComponent)")
                }
            } catch {
                DispatchQueue.main.async {
                    self.showToast("❌ 保存失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        var base = raw
        if let slash = base.lastIndex(of: "/") { base = String(base[base.index(after: slash)...]) }
        if let backslash = base.lastIndex(of: "\\") { base = String(base[base.index(after: backslash)...]) }
        let cleaned = base.unicodeScalars.map { scalar -> Character in
            if CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar.value < 32 {
                return "_"
            }
            switch scalar.value {
            case 58, 42, 63, 34, 60, 62, 124: // : * ? " < > |
                return "_"
            default:
                return Character(String(scalar))
            }
        }
        var name = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if name.isEmpty { name = "AGY-Tavern_export.bin" }
        if name.count > 160 { name = String(name.prefix(160)) }
        return name
    }

    private static func agyDocumentsDirectory() throws -> URL {
        let base = try FileManager.default.url(for: .documentDirectory,
                                              in: .userDomainMask,
                                              appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent("AGY-Tavern", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func pickUniqueFile(_ dir: URL, _ filename: String) -> URL {
        let candidate = dir.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return candidate }
        let dot = filename.lastIndex(of: ".")
        let stem: String
        let ext: String
        if let dot = dot {
            stem = String(filename[..<dot])
            ext = String(filename[filename.index(after: dot)...])
        } else {
            stem = filename
            ext = ""
        }
        for i in 1...999 {
            let name = ext.isEmpty ? "\(stem)_\(i)" : "\(stem)_\(i).\(ext)"
            let url = dir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return dir.appendingPathComponent("\(stem)_\(Int(Date().timeIntervalSince1970)).\(ext)")
    }

    // MARK: - Toast helper

    private func showToast(_ message: String) {
        DispatchQueue.main.async {
            guard let webView = self.webView else { return }
            let escaped = message.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
            webView.evaluateJavaScript(
                "if(typeof window.toast==='function'){toast('\(escaped)');}",
                completionHandler: nil)
        }
    }

    // MARK: - Argument helpers

    private func boolArg(_ args: [Any], _ index: Int) -> Bool {
        guard index < args.count else { return false }
        if let b = args[index] as? Bool { return b }
        if let s = args[index] as? String { return s == "true" || s == "1" }
        if let n = args[index] as? NSNumber { return n.boolValue }
        return false
    }

    private func stringArg(_ args: [Any], _ index: Int) -> String {
        guard index < args.count else { return "" }
        if let s = args[index] as? String { return s }
        if let n = args[index] as? NSNumber { return n.stringValue }
        return ""
    }

    private func floatArg(_ args: [Any], _ index: Int) -> Float {
        guard index < args.count else { return 1.0 }
        if let n = args[index] as? NSNumber { return n.floatValue }
        if let s = args[index] as? String, let v = Float(s) { return v }
        return 1.0
    }
}

// MARK: - AVSpeechSynthesizerDelegate

extension AgyNativeBridge: AVSpeechSynthesizerDelegate {
    private func utteranceId(for utterance: AVSpeechUtterance) -> String {
        let key = ObjectIdentifier(utterance)
        if let known = utteranceIds[key] { return known }
        return currentUtteranceId
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didStart utterance: AVSpeechUtterance) {
        dispatchTtsEvent("start", id: utteranceId(for: utterance), error: "")
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didFinish utterance: AVSpeechUtterance) {
        let uid = utteranceId(for: utterance)
        utteranceIds.removeValue(forKey: ObjectIdentifier(utterance))
        dispatchTtsEvent("done", id: uid, error: "")
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didCancel utterance: AVSpeechUtterance) {
        let uid = utteranceId(for: utterance)
        utteranceIds.removeValue(forKey: ObjectIdentifier(utterance))
        // Treat interruption as a finished utterance, matching Android behavior.
        dispatchTtsEvent("done", id: uid, error: "")
    }
}
