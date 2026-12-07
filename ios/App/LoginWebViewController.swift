// SPDX-License-Identifier: GPL-3.0-only
// 红果官网登录模态页（对齐桌面 account-controller.js 与 Android MainActivity.showLogin）：
//   - 独立 WKWebsiteDataStore.nonPersistent()，不注入任何用户脚本，绝不挂载 Native 桥；
//   - 主帧只允许 https://hongguoduanju.com 及其子域；
//   - 检测到 sessionid / sessionid_ss（或用户点「完成登录」）时，经 WKHTTPCookieStore.getAllCookies 异步提取
//     hongguoduanju.com / fqnovel.com 的 Cookie 串回调 onCookie；未登录关闭回调 onClosed；
//   - 关闭前清空该临时数据存储的全部网站数据，回调恰好一次。
import UIKit
import WebKit

final class LoginWebViewController: UIViewController {
    private let onCookie: (String) -> Void
    private let onClosed: () -> Void
    private let dataStore = WKWebsiteDataStore.nonPersistent()
    private var webView: WKWebView?
    private var finished = false
    private var inspecting = false
    private var inspectAgain = false

    init(onCookie: @escaping (String) -> Void, onClosed: @escaping () -> Void) {
        self.onCookie = onCookie
        self.onClosed = onClosed
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "红果官网登录"
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "取消", style: .plain, target: self, action: #selector(cancelTapped))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "完成登录", style: .done, target: self, action: #selector(doneTapped))

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.userContentController = WKUserContentController() // 空：无脚本、无 messageHandler
        configuration.allowsInlineMediaPlayback = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let webView = WKWebView(frame: view.bounds, configuration: configuration)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsLinkPreview = false
        view.addSubview(webView)
        self.webView = webView
        dataStore.httpCookieStore.add(self)
        webView.load(URLRequest(url: AccountCookies.loginURL))
    }

    @objc private func cancelTapped() {
        close(with: nil)
    }

    @objc private func doneTapped() {
        guard !finished else { return }
        navigationItem.rightBarButtonItem?.isEnabled = false
        dataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            let header = AccountCookies.header(from: cookies)
            self?.close(with: header.isEmpty ? nil : header)
        }
    }

    /// Cookie 变化 / 页面加载完成时检查登录态；串行化读取，期间再有变化则读完后补查一次。
    private func inspect() {
        guard !finished else { return }
        if inspecting { inspectAgain = true; return }
        inspecting = true
        dataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            DispatchQueue.main.async {
                guard let self else { return }
                self.inspecting = false
                guard !self.finished else { return }
                if AccountCookies.hasSession(cookies) {
                    self.close(with: AccountCookies.header(from: cookies))
                } else if self.inspectAgain {
                    self.inspectAgain = false
                    self.inspect()
                }
            }
        }
    }

    /// 结束登录：清空临时数据存储 → 关闭模态页 → 恰好一次回调。
    private func close(with cookie: String?) {
        let finish = { [weak self] in
            guard let self, !self.finished else { return }
            self.finished = true
            self.dataStore.httpCookieStore.remove(self)
            self.webView?.stopLoading()
            self.webView?.navigationDelegate = nil
            self.webView?.uiDelegate = nil
            let onCookie = self.onCookie, onClosed = self.onClosed
            // 清理完成前强持有自身，保证回调一定送达。
            self.dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { [self] in
                let notify = {
                    if let cookie, !cookie.isEmpty { onCookie(cookie) } else { onClosed() }
                }
                let presenter: UIViewController = self.navigationController ?? self
                if presenter.presentingViewController != nil {
                    presenter.dismiss(animated: true, completion: notify)
                } else {
                    notify()
                }
            }
        }
        if Thread.isMainThread { finish() } else { DispatchQueue.main.async(execute: finish) }
    }
}

extension LoginWebViewController: WKHTTPCookieStoreObserver {
    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        DispatchQueue.main.async { [weak self] in self?.inspect() }
    }
}

extension LoginWebViewController: WKNavigationDelegate, WKUIDelegate {
    /// 主帧（含新窗口）只允许红果官网；子帧仅允许 https 与 about:blank（验证码等第三方组件）。
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard !finished, let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if navigationAction.targetFrame?.isMainFrame ?? true {
            decisionHandler(AccountCookies.isOfficialLoginURL(url) ? .allow : .cancel)
        } else {
            decisionHandler(url.scheme?.lowercased() == "https" || url.absoluteString == "about:blank" ? .allow : .cancel)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        inspect()
    }

    /// target=_blank：官网链接在当前页打开，其余丢弃。
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, AccountCookies.isOfficialLoginURL(url) { webView.load(navigationAction.request) }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        guard !finished, viewIfLoaded?.window != nil, presentedViewController == nil else { completionHandler(); return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        guard !finished, viewIfLoaded?.window != nil, presentedViewController == nil else { completionHandler(false); return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }
}
