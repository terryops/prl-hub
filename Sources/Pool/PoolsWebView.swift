import SwiftUI
import WebKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// ============================================================
// Embedded Web Pools Comparison (pearlhub.net/?embed=pools)
// ------------------------------------------------------------
// Renders the live web Pools comparison table, Real Cost breakdown
// detail pages, and share donut directly inside WKWebView so pool
// data, Real Cost notes, and UI updates ship immediately from Web
// without waiting on App Store releases.
//
// Native shell responsibilities:
//   • Syncs app language, light/dark theme, and Modern/Classic palette
//     via URL params on first load and window.__pearlEmbed.setAppearance()
//     on live changes.
//   • Handles `usePoolFee` bridge messages to apply a pool's fee to
//     PRLStore and switch back to the Overview calculator.
//   • Keeps only pearlhub.net/?embed=pools inside the WebView; opens
//     pool websites, GitHub, API sources, and mailto links in the
//     system browser (App Review safe, no in-WebView escape).
// ============================================================

enum PoolsEmbedURL {
    static let host = "pearlhub.net"
    static let supportedLanguages: Set<String> = [
        "en", "ru", "zh-Hans", "zh-Hant", "vi", "id", "es", "pt-BR",
        "fr", "de", "it", "tr", "ja", "ko", "hi", "th",
    ]

    enum NavigationDecision: Equatable {
        case allowInWebView
        case openExternally
        case cancel
    }

    /// Maps the app's selected language (or resolved system locale when `.system`)
    /// to one of the 16 language codes supported by pearlhub.net.
    static func resolvedLanguage(selected: AppLanguage, systemPreferred: String?) -> String {
        if selected != .system { return selected.rawValue }
        guard let raw = systemPreferred?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "en"
        }
        let normalized = raw.replacingOccurrences(of: "_", with: "-")
        if let exact = supportedLanguages.first(where: { $0.caseInsensitiveCompare(normalized) == .orderedSame }) {
            return exact
        }
        let parts = normalized.lowercased().split(separator: "-").map(String.init)
        guard let base = parts.first else { return "en" }
        if base == "zh" {
            if parts.contains("hans") { return "zh-Hans" }
            if parts.contains("hant") || parts.contains("tw") || parts.contains("hk") || parts.contains("mo") {
                return "zh-Hant"
            }
            return "zh-Hans"
        }
        if base == "pt" { return "pt-BR" }
        return supportedLanguages.contains(base) ? base : "en"
    }

    static func make(lang: String, dark: Bool, palette: AppPalette) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/"
        components.queryItems = [
            URLQueryItem(name: "embed", value: "pools"),
            URLQueryItem(name: "client", value: "apple"),
            URLQueryItem(name: "lang", value: lang),
            URLQueryItem(name: "theme", value: dark ? "dark" : "light"),
            URLQueryItem(name: "palette", value: palette.rawValue),
        ]
        components.fragment = "pools"
        return components.url ?? URL(string: "https://pearlhub.net/?embed=pools&client=apple#pools")!
    }

    /// Only the embedded Pools page on pearlhub.net stays inside the WebView.
    /// External pool websites, audit API sources, GitHub, and mailto links open
    /// in the system browser / mail client.
    static func decision(for url: URL?) -> NavigationDecision {
        guard let url, let scheme = url.scheme?.lowercased() else { return .cancel }
        if scheme == "about" { return .allowInWebView }
        if scheme == "mailto" { return .openExternally }
        guard scheme == "https" || scheme == "http" else { return .cancel }
        if url.host?.lowercased() == host,
           let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            let rootPath = comps.path.isEmpty || comps.path == "/"
            let isPoolsEmbed = comps.queryItems?.contains(where: { $0.name == "embed" && $0.value == "pools" }) == true
            if rootPath && isPoolsEmbed {
                return .allowInWebView
            }
        }
        return .openExternally
    }

    /// Parses `{ fee: 2.86, ... }` from the `usePoolFee` WebKit script message
    /// into the 0...1 fraction expected by `PRLStore.cfg.poolFee`.
    static func feeFraction(from messageBody: Any) -> Double? {
        guard let dict = messageBody as? [String: Any],
              let number = dict["fee"] as? NSNumber else { return nil }
        // Reject booleans bridged as NSNumber.
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let pct = number.doubleValue
        guard pct.isFinite, pct >= 0, pct <= 100 else { return nil }
        return pct / 100.0
    }

    /// Safe JavaScript call for live language/theme/palette updates without reloading.
    static func appearanceScript(lang: String, dark: Bool, palette: AppPalette) -> String {
        let payload: [String: String] = [
            "lang": lang,
            "theme": dark ? "dark" : "light",
            "palette": palette.rawValue,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return ""
        }
        return "window.__pearlEmbed?.setAppearance(\(json));"
    }
}

// MARK: - SwiftUI container

struct EmbeddedPoolsSection: View {
    var refreshNonce: Int = 0
    var popToRootNonce: Int = 0
    var onUseFee: (Double?) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var loc = LocalizationManager.shared
    @AppStorage(AppPalette.key) private var paletteStored: String?

    @State private var loadState: LoadState = .loading
    @State private var reloadNonce = 0

    enum LoadState: Equatable {
        case loading
        case loaded
        case failed
    }

    private var palette: AppPalette {
        _ = paletteStored
        return AppPalette.current
    }

    private var resolvedLang: String {
        PoolsEmbedURL.resolvedLanguage(
            selected: loc.language,
            systemPreferred: LocBundleHolder.shared.languageCode ?? Locale.preferredLanguages.first
        )
    }

    var body: some View {
        ZStack {
            PoolsWebViewRepresentable(
                lang: resolvedLang,
                dark: colorScheme == .dark,
                palette: palette,
                reloadNonce: reloadNonce,
                refreshNonce: refreshNonce,
                popToRootNonce: popToRootNonce,
                onStateChange: { state in
                    if loadState != state { loadState = state }
                },
                onUseFee: onUseFee
            )
            .opacity(loadState == .failed ? 0 : 1)

            if loadState == .loading {
                ProgressView()
                    .controlSize(.regular)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if loadState == .failed {
                PearlEmptyState(systemImage: "server.rack", title: Loc("暂时无法获取矿池数据")) {
                    Button {
                        loadState = .loading
                        reloadNonce += 1
                    } label: {
                        Label(Loc("重试"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Weak script-message proxy (avoids WKUserContentController retain cycle)

@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(_ delegate: WKScriptMessageHandler) { self.delegate = delegate }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Shared Coordinator (iOS + macOS)

@MainActor
private final class PoolsWebCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    static let handlerNames = ["usePoolFee", "poolsRefreshed", "poolRoute"]

    struct Appearance: Equatable {
        let lang: String
        let dark: Bool
        let palette: AppPalette
    }

    weak var webView: WKWebView?
    var onStateChange: (EmbeddedPoolsSection.LoadState) -> Void
    var onUseFee: (Double?) -> Void

    var lastAppearance: Appearance?
    var lastReloadNonce = 0
    var lastRefreshNonce = 0
    var lastPopToRootNonce = 0
    var hasFinishedInitialLoad = false
    var inDetail = false

    #if os(iOS)
    weak var refreshControl: UIRefreshControl?
    private var refreshTimeout: Task<Void, Never>?
    #endif

    init(
        onStateChange: @escaping (EmbeddedPoolsSection.LoadState) -> Void,
        onUseFee: @escaping (Double?) -> Void
    ) {
        self.onStateChange = onStateChange
        self.onUseFee = onUseFee
    }

    func makeConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        let proxy = WeakScriptMessageHandler(self)
        for name in Self.handlerNames {
            config.userContentController.add(proxy, name: name)
        }
        return config
    }

    func detach(from webView: WKWebView) {
        #if os(iOS)
        refreshTimeout?.cancel()
        refreshTimeout = nil
        #endif
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        for name in Self.handlerNames {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: name)
        }
    }

    func loadInitial(in webView: WKWebView, appearance: Appearance) {
        self.webView = webView
        self.lastAppearance = appearance
        self.hasFinishedInitialLoad = false
        let url = PoolsEmbedURL.make(lang: appearance.lang, dark: appearance.dark, palette: appearance.palette)
        webView.load(URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 20))
    }

    func sync(
        in webView: WKWebView,
        appearance: Appearance,
        reloadNonce: Int,
        refreshNonce: Int,
        popToRootNonce: Int
    ) {
        self.webView = webView

        if reloadNonce != lastReloadNonce {
            lastReloadNonce = reloadNonce
            loadInitial(in: webView, appearance: appearance)
            return
        }

        if appearance != lastAppearance {
            lastAppearance = appearance
            if hasFinishedInitialLoad {
                let js = PoolsEmbedURL.appearanceScript(lang: appearance.lang, dark: appearance.dark, palette: appearance.palette)
                if !js.isEmpty {
                    webView.evaluateJavaScript(js, completionHandler: nil)
                }
            }
        }

        if refreshNonce != lastRefreshNonce {
            lastRefreshNonce = refreshNonce
            if hasFinishedInitialLoad {
                webView.evaluateJavaScript("window.__pearlEmbed?.refresh();", completionHandler: nil)
            }
        }

        if popToRootNonce != lastPopToRootNonce {
            lastPopToRootNonce = popToRootNonce
            if hasFinishedInitialLoad && inDetail {
                webView.evaluateJavaScript("window.__pearlEmbed?.back();", completionHandler: nil)
            }
        }
    }

    #if os(iOS)
    @objc func handlePullToRefresh(_ sender: UIRefreshControl) {
        refreshTimeout?.cancel()
        guard let webView else {
            sender.endRefreshing()
            return
        }
        if hasFinishedInitialLoad {
            webView.evaluateJavaScript("window.__pearlEmbed?.refresh();") { [weak self] _, error in
                if error != nil {
                    Task { @MainActor in
                        self?.endPullToRefresh()
                        self?.webView?.reload()
                    }
                }
            }
            refreshTimeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(6))
                self?.endPullToRefresh()
            }
        } else if let appearance = lastAppearance {
            loadInitial(in: webView, appearance: appearance)
            sender.endRefreshing()
        } else {
            sender.endRefreshing()
        }
    }

    private func endPullToRefresh() {
        refreshTimeout?.cancel()
        refreshTimeout = nil
        refreshControl?.endRefreshing()
    }
    #endif

    // MARK: WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        switch message.name {
        case "usePoolFee":
            let fraction = PoolsEmbedURL.feeFraction(from: message.body)
            onUseFee(fraction)
        case "poolsRefreshed":
            #if os(iOS)
            endPullToRefresh()
            #endif
        case "poolRoute":
            if let dict = message.body as? [String: Any], let detail = dict["detail"] as? Bool {
                inDetail = detail
            }
        default:
            break
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        switch PoolsEmbedURL.decision(for: navigationAction.request.url) {
        case .allowInWebView:
            return .allow
        case .openExternally:
            if let url = navigationAction.request.url {
                openExternal(url)
            }
            return .cancel
        case .cancel:
            return .cancel
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        hasFinishedInitialLoad = true
        onStateChange(.loaded)
        if let appearance = lastAppearance {
            let js = PoolsEmbedURL.appearanceScript(lang: appearance.lang, dark: appearance.dark, palette: appearance.palette)
            if !js.isEmpty {
                webView.evaluateJavaScript(js, completionHandler: nil)
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleLoadError(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleLoadError(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let appearance = lastAppearance {
            onStateChange(.loading)
            loadInitial(in: webView, appearance: appearance)
        } else {
            webView.reload()
        }
    }

    // MARK: WKUIDelegate (handles target="_blank" external links)

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        switch PoolsEmbedURL.decision(for: navigationAction.request.url) {
        case .allowInWebView:
            webView.load(navigationAction.request)
        case .openExternally:
            if let url = navigationAction.request.url {
                openExternal(url)
            }
        case .cancel:
            break
        }
        return nil
    }

    private func handleLoadError(_ error: Error) {
        let nsError = error as NSError
        // Ignore cancelled navigations and policy-change interruptions (external link handoffs).
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        #if os(iOS)
        endPullToRefresh()
        #endif
        if !hasFinishedInitialLoad {
            onStateChange(.failed)
        }
    }

    private func openExternal(_ url: URL) {
        #if os(iOS)
        UIApplication.shared.open(url)
        #elseif os(macOS)
        NSWorkspace.shared.open(url)
        #endif
    }
}

// MARK: - Platform Representable

#if os(iOS)
private struct PoolsWebViewRepresentable: UIViewRepresentable {
    let lang: String
    let dark: Bool
    let palette: AppPalette
    let reloadNonce: Int
    let refreshNonce: Int
    let popToRootNonce: Int
    let onStateChange: (EmbeddedPoolsSection.LoadState) -> Void
    let onUseFee: (Double?) -> Void

    func makeCoordinator() -> PoolsWebCoordinator {
        PoolsWebCoordinator(onStateChange: onStateChange, onUseFee: onUseFee)
    }

    func makeUIView(context: Context) -> WKWebView {
        let coordinator = context.coordinator
        let webView = WKWebView(frame: .zero, configuration: coordinator.makeConfiguration())
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.underPageBackgroundColor = .clear
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.alwaysBounceVertical = true

        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(coordinator, action: #selector(PoolsWebCoordinator.handlePullToRefresh(_:)), for: .valueChanged)
        webView.scrollView.refreshControl = refreshControl
        coordinator.refreshControl = refreshControl

        coordinator.lastReloadNonce = reloadNonce
        coordinator.lastRefreshNonce = refreshNonce
        coordinator.lastPopToRootNonce = popToRootNonce
        coordinator.loadInitial(in: webView, appearance: .init(lang: lang, dark: dark, palette: palette))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onStateChange = onStateChange
        context.coordinator.onUseFee = onUseFee
        context.coordinator.sync(
            in: webView,
            appearance: .init(lang: lang, dark: dark, palette: palette),
            reloadNonce: reloadNonce,
            refreshNonce: refreshNonce,
            popToRootNonce: popToRootNonce
        )
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: PoolsWebCoordinator) {
        coordinator.detach(from: webView)
    }
}
#elseif os(macOS)
private struct PoolsWebViewRepresentable: NSViewRepresentable {
    let lang: String
    let dark: Bool
    let palette: AppPalette
    let reloadNonce: Int
    let refreshNonce: Int
    let popToRootNonce: Int
    let onStateChange: (EmbeddedPoolsSection.LoadState) -> Void
    let onUseFee: (Double?) -> Void

    func makeCoordinator() -> PoolsWebCoordinator {
        PoolsWebCoordinator(onStateChange: onStateChange, onUseFee: onUseFee)
    }

    func makeNSView(context: Context) -> WKWebView {
        let coordinator = context.coordinator
        let webView = WKWebView(frame: .zero, configuration: coordinator.makeConfiguration())
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.underPageBackgroundColor = .clear
        webView.allowsBackForwardNavigationGestures = true

        coordinator.lastReloadNonce = reloadNonce
        coordinator.lastRefreshNonce = refreshNonce
        coordinator.lastPopToRootNonce = popToRootNonce
        coordinator.loadInitial(in: webView, appearance: .init(lang: lang, dark: dark, palette: palette))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onStateChange = onStateChange
        context.coordinator.onUseFee = onUseFee
        context.coordinator.sync(
            in: webView,
            appearance: .init(lang: lang, dark: dark, palette: palette),
            reloadNonce: reloadNonce,
            refreshNonce: refreshNonce,
            popToRootNonce: popToRootNonce
        )
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: PoolsWebCoordinator) {
        coordinator.detach(from: webView)
    }
}
#endif
