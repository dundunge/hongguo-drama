// SPDX-License-Identifier: GPL-3.0-only
// 主界面：WKWebView 承载 ios/build/web-assets（经本机 127.0.0.1 HTTP 服务加载），并实现 Native 桥宿主。
//   - 每次启动生成 sid（32B Base64URL）与 syncPrefix（"hg-sync:" + 16B hex + ":"）；每次主帧跨文档导航生成新 docId，
//     三者经 atDocumentStart 用户脚本注入 window.__HG_IOS_CONFIG__；
//   - 冷启动：立即显示原生加载视图，本机存储与 HTTP 服务在后台队列启动（主线程绝不阻塞），失败显示「重试」；
//   - 同步原语：WKUIDelegate prompt，仅主帧 + 本机 origin + syncPrefix 前缀时交给 BridgeDispatcher.handleSync；
//   - 异步能力：WKScriptMessageHandler（weak 代理避免循环引用）→ BridgeDispatcher.handleAsync（按 docId 隔离代次）；
//   - 所有 Swift → JS 回调切主线程，参数经 JSCallback（JSONSerialization）编码；
//   - 主帧只允许停留在本机 origin，外部页面一律拦截，永远拿不到 Native 桥。
import UIKit
import WebKit

/// 打破 WKUserContentController → handler → 控制器 的强引用环。
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

final class MainViewController: UIViewController {
    private static let portDefaultsKey = "io.github.hongguo.ipad.loopbackPort"

    private let sid: String
    private let syncPrefix: String
    private var storage: StorageService?
    private var dispatcher: BridgeDispatcher?
    private var server: LocalLoopbackServer?
    private var webView: WKWebView?
    private var port: UInt16 = 0
    private var docId = ""
    private var starting = false
    private weak var loginController: LoginWebViewController?
    private weak var statusView: UIView?

    private var origin: String { "http://127.0.0.1:\(port)" }

    init() {
        sid = HGBase64.url(Self.secureRandom(32))
        syncPrefix = "hg-sync:" + Self.secureRandom(16).map { String(format: "%02x", $0) }.joined() + ":"
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        startServices()
    }

    // MARK: 启动（后台队列）

    /// 后台创建存储并启动 / 恢复本机 HTTP 服务；成功后在主线程装配 WebView 并加载首页，失败显示可重试的错误。
    private func startServices() {
        guard !starting else { return }
        starting = true
        showStatus(.loading)
        let existing = (storage, dispatcher, server)
        let saved = UserDefaults.standard.integer(forKey: Self.portDefaultsKey)
        let sid = self.sid
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { () -> (StorageService, BridgeDispatcher, LocalLoopbackServer, UInt16) in
                if let storage = existing.0, let dispatcher = existing.1, let server = existing.2 {
                    return (storage, dispatcher, server, try server.ensureRunning().port)
                }
                let storage = try StorageService(roots: .standard())
                storage.cleanupOnLaunch()
                let dispatcher = BridgeDispatcher(storage: storage, network: NetworkService(storage: storage),
                                                  sealer: KeychainSealer(store: KeychainSealKeyStore()))
                guard let resources = Bundle.main.resourceURL else { throw BridgeError.storage("找不到应用资源目录") }
                let assets = resources.appendingPathComponent("web-assets", isDirectory: true)
                guard FileManager.default.fileExists(atPath: assets.appendingPathComponent("index.html").path) else {
                    throw BridgeError.storage("应用包缺少 web-assets")
                }
                let server = LocalLoopbackServer(webAssetsDir: assets, sid: sid, storage: storage)
                return (storage, dispatcher, server, try server.start(preferredPort: UInt16(exactly: saved)))
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.starting = false
                switch result {
                case .success(let (storage, dispatcher, server, port)):
                    (self.storage, self.dispatcher, self.server) = (storage, dispatcher, server)
                    self.port = port
                    UserDefaults.standard.set(Int(port), forKey: Self.portDefaultsKey)
                    if self.webView == nil { self.setUpWebView() }
                    self.loadApp()
                case .failure(let error):
                    self.showStatus(.failed((error as? BridgeError)?.message ?? "本机服务启动失败"))
                }
            }
        }
    }

    // MARK: 原生加载 / 错误视图（明暗自适应）

    private enum Status {
        case loading
        case failed(String)
    }

    private func showStatus(_ status: Status) {
        hideStatus()
        let container = UIView()
        container.backgroundColor = .systemBackground
        container.translatesAutoresizingMaskIntoConstraints = false
        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        let label = UILabel()
        label.textColor = .secondaryLabel
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.textAlignment = .center
        switch status {
        case .loading:
            let spinner = UIActivityIndicatorView(style: .large)
            spinner.startAnimating()
            stack.addArrangedSubview(spinner)
            label.text = "正在启动本地服务…"
            stack.addArrangedSubview(label)
        case .failed(let message):
            let icon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle"))
            icon.tintColor = .systemOrange
            icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 40)
            stack.addArrangedSubview(icon)
            label.text = "红果短剧暂时无法启动\n\(message)"
            label.textColor = .label
            stack.addArrangedSubview(label)
            var configuration = UIButton.Configuration.filled()
            configuration.title = "重试"
            configuration.buttonSize = .large
            let retry = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in self?.retry() })
            stack.addArrangedSubview(retry)
        }
        container.addSubview(stack)
        view.addSubview(container)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.layoutMarginsGuide.trailingAnchor),
        ])
        statusView = container
    }

    private func hideStatus() {
        statusView?.removeFromSuperview()
        statusView = nil
    }

    /// 重试：重新启动（或恢复）本机服务后重新加载首页。
    private func retry() {
        startServices()
    }

    // MARK: WebView

    private func setUpWebView() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.websiteDataStore = .default()
        let controller = WKUserContentController()
        controller.add(WeakScriptMessageHandler(self), name: HGProtocol.messageHandler)
        configuration.userContentController = controller

        let webView = WKWebView(frame: view.bounds, configuration: configuration)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.uiDelegate = self
        webView.navigationDelegate = self
        view.insertSubview(webView, at: 0)
        self.webView = webView
    }

    /// 新文档代次：生成 docId，取消旧文档在途任务，并重写 atDocumentStart 配置脚本。
    /// window.__HG_IOS_CONFIG__：冻结、不可写、不可重定义；仅在本机 origin 的主帧注入。
    private func beginDocument() {
        guard let dispatcher, let controller = webView?.configuration.userContentController else { return }
        docId = HGBase64.url(Self.secureRandom(18))
        dispatcher.beginDocument(docId)
        let config: [String: Any] = ["origin": origin, "sid": sid, "syncPrefix": syncPrefix, "docId": docId, "version": HGProtocol.version]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8),
              let originData = try? JSONSerialization.data(withJSONObject: [origin]),
              let originLiteral = String(data: originData, encoding: .utf8) else { return }
        let source = """
            (function(){
              if (window.location.origin !== \(originLiteral)[0]) return;
              var config = Object.freeze(\(json));
              Object.defineProperty(window, "\(HGProtocol.configGlobal)", { value: config, writable: false, configurable: false, enumerable: false });
            })();
            """
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    private func loadApp() {
        guard let webView, let url = URL(string: origin + "/") else { return }
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
    }

    private func isLocal(_ url: URL?) -> Bool {
        guard let url, url.scheme == "http", url.host == "127.0.0.1", let urlPort = url.port else { return false }
        return port != 0 && urlPort == Int(port) && url.user == nil && url.password == nil
    }

    private func isLocal(_ origin: WKSecurityOrigin) -> Bool {
        origin.protocol == "http" && origin.host == "127.0.0.1" && port != 0 && origin.port == Int(port)
    }

    /// 同文档内的锚点跳转（不新建文档、不重跑用户脚本）不得轮换 docId。
    private func isSameDocument(_ action: WKNavigationAction) -> Bool {
        guard action.navigationType != .reload, let target = action.request.url, target.fragment != nil,
              let current = webView?.url else { return false }
        let strip = { (url: URL) -> String in url.absoluteString.components(separatedBy: "#")[0] }
        return strip(target) == strip(current)
    }

    /// Swift → JS：只在主线程、只对仍停留在本机 origin（且 docId 未变，如指定）的页面执行。
    private func callJS(_ name: String, _ arguments: [Any], docId expected: String? = nil) {
        guard let script = JSCallback.script(name, arguments) else { return }
        let run = { [weak self] in
            guard let self, let webView = self.webView, self.isLocal(webView.url) else { return }
            if let expected, expected != self.docId { return }
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
    }

    private var topPresenter: UIViewController {
        var top: UIViewController = self
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    private static func secureRandom(_ count: Int) -> Data {
        if let bytes = try? CryptoService.random(length: count) { return bytes }
        var generator = SystemRandomNumberGenerator() // Apple 平台为 arc4random，同样是密码学安全随机源
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    // MARK: 前后台

    func sceneDidEnterBackground() {
        callJS(HGProtocol.Callback.appState, ["background"])
    }

    /// 回前台：后台挂起可能让系统回收监听套接字。后台线程探测 / 重绑（端口被占用则换随机端口），
    /// 端口变化时重新加载页面（导航时自动生成新 docId 并注入新 origin，旧文档的在途任务全部取消）。
    func sceneWillEnterForeground() {
        guard let server, !starting else {
            callJS(HGProtocol.Callback.appState, ["foreground"])
            return
        }
        starting = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try server.ensureRunning() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.starting = false
                switch result {
                case .success(let state) where state.changed || self.webView == nil:
                    self.port = state.port
                    UserDefaults.standard.set(Int(state.port), forKey: Self.portDefaultsKey)
                    if self.webView == nil { self.setUpWebView() }
                    self.showStatus(.loading)
                    self.loadApp()
                case .success:
                    self.callJS(HGProtocol.Callback.appState, ["foreground"])
                case .failure:
                    self.showStatus(.failed("本机媒体服务无法恢复"))
                }
            }
        }
    }
}

// MARK: - Native 桥

extension MainViewController: WKScriptMessageHandler, BridgeResponder, BridgeUIDelegate {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == HGProtocol.messageHandler, message.webView === webView, message.frameInfo.isMainFrame,
              isLocal(message.frameInfo.securityOrigin), let dispatcher else { return }
        dispatcher.handleAsync(message.body, ui: self, responder: self)
    }

    func bridgeRespond(id: Int, json: String, docId: String) {
        callJS(HGProtocol.Callback.response, [id, json, docId], docId: docId)
    }

    func bridgeProgress(id: Int, received: Int64, total: Int64, docId: String) {
        callJS(HGProtocol.Callback.progress, [id, NSNumber(value: received), NSNumber(value: total), docId], docId: docId)
    }

    /// 返回登录页是否真正处于展示状态。
    func bridgeOpenAccountLogin() -> Bool {
        if let login = loginController, login.viewIfLoaded?.window != nil || login.navigationController?.presentingViewController != nil {
            return true
        }
        let presenter = topPresenter
        guard presenter.viewIfLoaded?.window != nil, !presenter.isBeingDismissed, !presenter.isBeingPresented else { return false }
        let login = LoginWebViewController(onCookie: { [weak self] cookie in
            self?.callJS(HGProtocol.Callback.accountCookie, [cookie])
        }, onClosed: { [weak self] in
            self?.callJS(HGProtocol.Callback.accountLoginClosed, [])
        })
        let navigation = UINavigationController(rootViewController: login)
        navigation.modalPresentationStyle = .pageSheet
        navigation.isModalInPresentation = true // 禁止下滑关闭，确保一定经过「完成 / 取消」并清空登录数据
        loginController = login
        presenter.present(navigation, animated: true)
        return true
    }

    func bridgeSetAwake(_ enabled: Bool) {
        let apply = { UIApplication.shared.isIdleTimerDisabled = enabled }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    func bridgeOpenExternalURL(_ url: URL, completion: @escaping (Bool) -> Void) {
        guard let checked = HostGuard.externalURL(url.absoluteString) else { completion(false); return }
        DispatchQueue.main.async {
            UIApplication.shared.open(checked, options: [:]) { completion($0) }
        }
    }
}

// MARK: - WKUIDelegate

extension MainViewController: WKUIDelegate {
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let prefix = syncPrefix.utf8
        guard webView === self.webView, frame.isMainFrame, isLocal(frame.securityOrigin), prompt.utf8.starts(with: prefix),
              let dispatcher else {
            completionHandler(nil)
            return
        }
        completionHandler(dispatcher.handleSync(String(decoding: prompt.utf8.dropFirst(prefix.count), as: UTF8.self)))
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        guard frame.isMainFrame, isLocal(frame.securityOrigin), viewIfLoaded?.window != nil else { completionHandler(); return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        topPresenter.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        guard frame.isMainFrame, isLocal(frame.securityOrigin), viewIfLoaded?.window != nil else { completionHandler(false); return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        topPresenter.present(alert, animated: true)
    }

    /// window.open / target=_blank：不创建新 WebView；用户点击的公网 https 链接交给系统浏览器。
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url,
           let external = HostGuard.externalURL(url.absoluteString) {
            UIApplication.shared.open(external, options: [:], completionHandler: nil)
        }
        return nil
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }
}

// MARK: - WKNavigationDelegate

extension MainViewController: WKNavigationDelegate {
    /// 主帧只允许本机 origin；放行跨文档导航前轮换 docId（用户脚本在新文档开始时注入新配置）。
    /// 其余导航全部取消（用户点击的公网 https 链接交给系统浏览器）。
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        if isLocal(url) {
            if navigationAction.targetFrame?.isMainFrame != false, !isSameDocument(navigationAction) { beginDocument() }
            decisionHandler(.allow)
            return
        }
        if navigationAction.targetFrame?.isMainFrame == false, url?.absoluteString == "about:blank" {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        if navigationAction.navigationType == .linkActivated, let url, let external = HostGuard.externalURL(url.absoluteString) {
            UIApplication.shared.open(external, options: [:], completionHandler: nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if isLocal(webView.url) { hideStatus() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        mainDocumentFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        mainDocumentFailed(error)
    }

    /// 主文档加载失败：被新导航取代（NSURLErrorCancelled）或被策略拦截（WebKit 102）不算失败，其余显示可重试的错误。
    private func mainDocumentFailed(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        showStatus(.failed("页面加载失败（\(nsError.code)）"))
    }

    /// WebContent 进程被系统回收（内存压力 / 长时间后台）：重新加载应用页（导航时生成新 docId）。
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        showStatus(.loading)
        loadApp()
    }
}
