//
//  WebViewController.swift
//  AGY-Tavern
//
//  Hosts the WKWebView that renders the local / companion AGY-Tavern web UI.
//  Owns the launch / error overlays, navigation policy, native prompt panel,
//  file picker and content-process termination recovery.
//

import Combine
import UIKit
import UniformTypeIdentifiers
import WebKit

final class WebViewController: UIViewController {

    // MARK: - Dependencies & state

    private let runtime: RuntimeManager
    private var bridge: AgyNativeBridge!
    private var webView: WKWebView!
    private var cancellables = Set<AnyCancellable>()

    private var launchOverlay: UIView!
    private var statusLabel: UILabel!
    private var spinner: UIActivityIndicatorView!
    private var errorOverlay: UIView!
    private var errorLabel: UILabel!
    private var retryButton: UIButton!

    private var pendingFileCompletion: (([URL]?) -> Void)?
    private var documentPicker: UIDocumentPickerViewController?
    private var hasInitialLoaded: Bool = false

    // MARK: - Initialization

    init(runtime: RuntimeManager) {
        self.runtime = runtime
        super.init(nibName: nil, bundle: nil)
        commonSetup()
    }

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        self.runtime = RuntimeManager.shared
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        commonSetup()
    }

    convenience init() {
        self.init(runtime: RuntimeManager.shared)
    }

    required init?(coder: NSCoder) {
        self.runtime = RuntimeManager.shared
        super.init(coder: coder)
        commonSetup()
    }

    private func commonSetup() {
        let config = WKWebViewConfiguration()
        let preferences = WKPreferences()
        preferences.javaScriptEnabled = true
        config.preferences = preferences
        config.mediaPlaybackRequiresUserAction = false

        let contentController = WKUserContentController()
        bridge = AgyNativeBridge(webView: nil, runtime: runtime, localPortProvider: { [weak self] in
            self?.runtime.readyPort
        })
        contentController.add(bridge, name: "agy")
        contentController.addUserScript(AgyScriptShim.userScript())
        config.userContentController = contentController

        webView = WKWebView(frame: .zero, configuration: config)
        webView.backgroundColor = Self.hexColor("#0E1018")
        bridge.webView = webView
        bridge.viewController = self
        webView.navigationDelegate = self
        webView.uiDelegate = self

        buildOverlays()

        runtime.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in self?.applyState(state) }
            .store(in: &cancellables)

        if case .idle = runtime.state {
            runtime.startIfNeeded()
        }
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Self.hexColor("#0E1018")

        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        launchOverlay.translatesAutoresizingMaskIntoConstraints = false
        errorOverlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(launchOverlay)
        view.addSubview(errorOverlay)
        NSLayoutConstraint.activate([
            launchOverlay.topAnchor.constraint(equalTo: view.topAnchor),
            launchOverlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            launchOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            launchOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            errorOverlay.topAnchor.constraint(equalTo: view.topAnchor),
            errorOverlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            errorOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            errorOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
    }

    override var prefersStatusBarHidden: Bool {
        bridge?.prefersStatusBarHidden ?? false
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        bridge?.preferredStatusBarStyle ?? .lightContent
    }

    // MARK: - State application

    private func applyState(_ state: RuntimeManager.State) {
        switch state {
        case .idle, .starting:
            showLaunchOverlay(status: "AGY-Tavern 正在唤醒本地引擎…")
        case .ready(let port):
            showLaunchOverlay(status: "正在加载页面…")
            bridge.loadInitialDestination(in: webView, runtimePort: port)
        case .failed(let message):
            showErrorOverlay(message)
        }
    }

    // MARK: - Overlay construction

    private func buildOverlays() {
        launchOverlay = UIView()
        launchOverlay.backgroundColor = Self.hexColor("#0E1018")

        let titleLabel = UILabel()
        titleLabel.text = "AGY-Tavern"
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.textColor = Self.hexColor("#EEF1FF")
        titleLabel.textAlignment = .center
        titleLabel.attributedText = NSAttributedString(
            string: "AGY-Tavern",
            attributes: [
                .font: UIFont.systemFont(ofSize: 22, weight: .bold),
                .foregroundColor: Self.hexColor("#EEF1FF"),
                .kern: 1.2
            ])

        spinner = UIActivityIndicatorView(style: .large)
        spinner.color = Self.hexColor("#CFD8FF")
        spinner.startAnimating()

        statusLabel = UILabel()
        statusLabel.font = .systemFont(ofSize: 13.5)
        statusLabel.textColor = Self.hexColor("#CFD8FF")
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0
        statusLabel.text = "AGY-Tavern 正在唤醒本地引擎…"

        let stack = UIStackView(arrangedSubviews: [titleLabel, spinner, statusLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        launchOverlay.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: launchOverlay.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: launchOverlay.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: launchOverlay.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: launchOverlay.trailingAnchor, constant: -32)
        ])

        errorOverlay = UIView()
        errorOverlay.backgroundColor = Self.hexColor("#0E1018")
        errorOverlay.isHidden = true

        errorLabel = UILabel()
        errorLabel.font = .systemFont(ofSize: 15)
        errorLabel.textColor = Self.hexColor("#FFB4B4")
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0

        retryButton = UIButton(type: .roundedRect)
        retryButton.setTitle("重试", for: .normal)
        retryButton.setTitleColor(.white, for: .normal)
        retryButton.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        retryButton.backgroundColor = Self.hexColor("#8B7CFF")
        retryButton.layer.cornerRadius = 12
        retryButton.contentEdgeInsets = UIEdgeInsets(top: 10, left: 28, bottom: 10, right: 28)
        retryButton.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)

        let errorStack = UIStackView(arrangedSubviews: [errorLabel, retryButton])
        errorStack.axis = .vertical
        errorStack.alignment = .center
        errorStack.spacing = 18
        errorStack.translatesAutoresizingMaskIntoConstraints = false
        errorOverlay.addSubview(errorStack)
        NSLayoutConstraint.activate([
            errorStack.centerXAnchor.constraint(equalTo: errorOverlay.centerXAnchor),
            errorStack.centerYAnchor.constraint(equalTo: errorOverlay.centerYAnchor),
            errorStack.leadingAnchor.constraint(greaterThanOrEqualTo: errorOverlay.leadingAnchor, constant: 32),
            errorStack.trailingAnchor.constraint(lessThanOrEqualTo: errorOverlay.trailingAnchor, constant: -32)
        ])
    }

    private func showLaunchOverlay(status: String) {
        errorOverlay.isHidden = true
        launchOverlay.isHidden = false
        launchOverlay.alpha = 1
        statusLabel.text = status
        spinner.startAnimating()
    }

    private func showErrorOverlay(_ message: String) {
        launchOverlay.isHidden = true
        errorOverlay.isHidden = false
        errorLabel.text = message
    }

    private func dismissLaunchOverlay() {
        guard !launchOverlay.isHidden, launchOverlay.alpha > 0 else { return }
        UIView.animate(withDuration: 0.28, delay: 0, options: .curveEaseOut) {
            self.launchOverlay.alpha = 0
        } completion: { _ in
            self.launchOverlay.isHidden = true
            self.launchOverlay.alpha = 1
        }
    }

    @objc private func retryTapped() {
        runtime.start()
    }

    // MARK: - Helpers

    private static func hexColor(_ hex: String) -> UIColor {
        AgyNativeBridge.parseHexColor(hex) ?? UIColor(red: 0x0E / 255, green: 0x10 / 255,
                                                     blue: 0x18 / 255, alpha: 1)
    }
}

// MARK: - WKNavigationDelegate

extension WebViewController: WKNavigationDelegate {

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow, preferences)
            return
        }
        if navigationAction.isMainFrame,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            let host = url.host ?? ""
            let isLoopback = host == "127.0.0.1" || host == "localhost"
            let remoteHost = bridge.activeRemoteHost
            if !isLoopback && host != remoteHost {
                // External web link: hand off to the system browser.
                decisionHandler(.cancel, preferences)
                UIApplication.shared.open(url)
                return
            }
        }
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if let response = navigationResponse.response as? HTTPURLResponse,
           navigationResponse.isMainFrame,
           response.statusCode >= 400 {
            showErrorOverlay("服务返回异常（HTTP \(response.statusCode)），请稍后重试或切换连接模式")
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        showErrorOverlay("页面加载失败：\(error.localizedDescription)\n请检查本机引擎或电脑端地址后重试")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        showErrorOverlay("页面连接失败：\(error.localizedDescription)\n请检查本机引擎或电脑端地址后重试")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        hasInitialLoaded = true
        dismissLaunchOverlay()
    }
}

// MARK: - WKUIDelegate

extension WebViewController: WKUIDelegate {

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let prefix = "__AGY_NATIVE__"
        if prompt.hasPrefix(prefix) {
            let json = String(prompt.dropFirst(prefix.count))
            completionHandler(bridge.handleSyncPrompt(json))
        } else {
            // Ordinary frontend prompt(): present a native text input dialog.
            presentInputPrompt(title: prompt, defaultText: defaultText, completion: completionHandler)
        }
    }

    private func presentInputPrompt(title: String, defaultText: String?, completion: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        alert.addTextField { textField in
            textField.text = defaultText
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            completion(nil)
        })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completion(alert.textFields?.first?.text)
        })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        pendingFileCompletion = completionHandler
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        documentPicker = picker
        present(picker, animated: true)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }
}

// MARK: - UIDocumentPickerDelegate

extension WebViewController: UIDocumentPickerDelegate {

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        pendingFileCompletion?(urls)
        pendingFileCompletion = nil
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        pendingFileCompletion?(nil)
        pendingFileCompletion = nil
    }
}
