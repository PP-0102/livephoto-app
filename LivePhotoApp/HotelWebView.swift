import SwiftUI
import UIKit
import WebKit

// MARK: - In-app browser for hotel pages (Meituan login / Ctrip verify)
//
// Why a WebView instead of a hidden download:
// - Meituan's hotel detail page needs a login, and its login can hit a
//   slider / SMS verification. That can only be done by a real person
//   in a real browser. The WebView IS that browser, inside the app:
//   the user logs in once, scrolls the page so lazy images load, then
//   taps 抓取图片. Cookies stay in the WebView; nothing is uploaded.
// - Ctrip needs no login, but if it ever shows a verification page the
//   same sheet is the fallback.
// - It is also the login / publish browser: the user logs into the
//   Ctrip content center (we.ctrip.com) or Meituan here once, and the
//   login cookies stay in this app's WebView, so the publish page opens
//   already logged in. That login does NOT carry over to the Ctrip /
//   Meituan apps themselves — they keep their own login state.
// - The extraction itself reuses the Swift resolvers: 抓取 reads the
//   rendered page HTML (document.documentElement.outerHTML) and hands
//   it to CtripResolver / MeituanResolver, so there is only one copy
//   of the parsing logic.
// - iOS 15.0+ compatible: WKWebView + UIViewControllerRepresentable,
//   no iOS 16+ API.

struct HotelWebView: UIViewControllerRepresentable {
    let platform: MediaPlatform
    let pageUrl: String
    /// Called with the rendered HTML when the user taps 抓取图片.
    let onExtract: (String) -> Void
    let onClose: () -> Void
    /// Login / publish mode: a custom hint replaces the hotel guidance,
    /// a custom title replaces "酒店页", and `showGrab = false` hides
    /// the 抓取图片 button (there is nothing to extract on a login or
    /// publish page). Defaults keep the original hotel behaviour, so
    /// existing call sites are unchanged.
    let hint: String? = nil
    let screenTitle: String? = nil
    let showGrab: Bool = true
    /// Explicit init: the memberwise init is not reliable here (the
    /// compiler resolved the 7-argument call site to a 4-argument init
    /// and rejected hint / screenTitle / showGrab as extra arguments),
    /// so spell it out. The last three default to hotel behaviour.
    init(platform: MediaPlatform, pageUrl: String,
         onExtract: @escaping (String) -> Void, onClose: @escaping () -> Void,
         hint: String? = nil, screenTitle: String? = nil, showGrab: Bool = true) {
        self.platform = platform
        self.pageUrl = pageUrl
        self.onExtract = onExtract
        self.onClose = onClose
        self.hint = hint
        self.screenTitle = screenTitle
        self.showGrab = showGrab
    }

    func makeUIViewController(context: Context) -> HotelWebViewController {
        let vc = HotelWebViewController(platform: platform, pageUrl: pageUrl,
                                        onExtract: onExtract, onClose: onClose,
                                        hint: hint, screenTitle: screenTitle,
                                        showGrab: showGrab)
        return vc
    }

    func updateUIViewController(_ uiViewController: HotelWebViewController, context: Context) {}
}

final class HotelWebViewController: UIViewController, WKNavigationDelegate {
    private let platform: MediaPlatform
    private let pageUrl: String
    private let onExtract: (String) -> Void
    private let onClose: () -> Void
    private let hint: String?
    private let screenTitle: String?
    private let showGrab: Bool
    private var webView: WKWebView!
    private var statusLabel: UILabel!

    init(platform: MediaPlatform, pageUrl: String,
         onExtract: @escaping (String) -> Void, onClose: @escaping () -> Void,
         hint: String? = nil, screenTitle: String? = nil, showGrab: Bool = true) {
        self.platform = platform
        self.pageUrl = pageUrl
        self.onExtract = onExtract
        self.onClose = onClose
        self.hint = hint
        self.screenTitle = screenTitle
        self.showGrab = showGrab
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        title = screenTitle ?? (platform.displayName + "酒店页")

        let config = WKWebViewConfiguration()
        config.applicationNameForUserAgent = "Version/17.0 Mobile/15E148 Safari/604.1"
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)

        let toolbar = UIToolbar()
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toolbar)

        statusLabel = UILabel()
        statusLabel.font = .systemFont(ofSize: 13)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 2
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusLabel)

        let closeItem = UIBarButtonItem(title: "关闭", style: .plain,
                                        target: self, action: #selector(closeTapped))
        let flex = UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil)
        if showGrab {
            let grabItem = UIBarButtonItem(title: "抓取图片", style: .done,
                                           target: self, action: #selector(grabTapped))
            toolbar.items = [closeItem, flex, grabItem]
        } else {
            toolbar.items = [closeItem, flex]
        }

        NSLayoutConstraint.activate([
            statusLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            webView.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 8),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: toolbar.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            toolbar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
        ])

        statusLabel.text = hint ?? (platform == .meituan
            ? "美团需要登录：请先登录，往下滑动把房型图都加载出来，再点「抓取图片」。"
            : "如果页面出现验证，请先完成验证，往下滑动加载图片，再点「抓取图片」。")
        if let url = URL(string: pageUrl) {
            webView.load(URLRequest(url: url))
        }
    }

    @objc private func closeTapped() { onClose() }

    @objc private func grabTapped() {
        statusLabel.text = "正在抓取…"
        webView.evaluateJavaScript("document.documentElement.outerHTML") { [weak self] result, error in
            guard let self = self else { return }
            if let html = result as? String, !html.isEmpty {
                self.onExtract(html)
            } else {
                self.statusLabel.text = "抓取失败，请等页面加载完再试一次。"
            }
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Login / publish mode keeps its own hint; hotel mode shows the
        // loaded guidance.
        if hint == nil {
            statusLabel.text = (platform == .meituan
                ? "页面已加载。请登录（如需），往下滑动加载房型图，再点「抓取图片」。"
                : "页面已加载。往下滑动加载图片，再点「抓取图片」。")
        }
    }
}
