import Foundation
import WebKit
import SwiftUI

@MainActor
final class SessionAuth: ObservableObject {
    private static let service = "com.deven.personalassistant.session"
    private static let account = "cookie"

    @Published var cookieHeader: String = ""
    @Published var summary: String = "未登录"

    init() {
        if let data = KeychainStore.load(service: Self.service, account: Self.account),
           let saved = String(data: data, encoding: .utf8), !saved.isEmpty {
            cookieHeader = saved
            summary = Self.describe(saved)
        }
    }

    func captureCookies() async {
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { list in
                continuation.resume(returning: list)
            }
        }
        let mate = cookies.filter { $0.domain.contains("deventsang.dynv6.net") }
        let header = mate.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        guard !header.isEmpty, mate.contains(where: { $0.name == "session" }) else {
            summary = "未获取到登录会话（请完成登录）"
            return
        }
        cookieHeader = header
        _ = KeychainStore.save(Data(header.utf8), service: Self.service, account: Self.account)
        summary = Self.describe(header)
    }

    func clear() {
        cookieHeader = ""
        KeychainStore.delete(service: Self.service, account: Self.account)
        summary = "未登录"
    }

    // M1.7.11 r4: drop Keycloak cookies cached by the embedded WKWebView so re-login really asks for credentials.
    static func clearWebCookies() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeCookies], modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
    }

    private static func describe(_ header: String) -> String {
        let names = header.split(separator: ";").map { part -> String in
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            return trimmed.split(separator: "=", maxSplits: 1).first.map(String.init) ?? trimmed
        }
        return "已登录（cookie: \(names.joined(separator: ", "))，长度 \(header.count)）"
    }
}

final class WebLoginModel: ObservableObject {
    @Published var errorMessage: String?
    @Published var reloadToken = 0

    func retry() {
        errorMessage = nil
        reloadToken += 1
    }
}

struct WebLoginView: UIViewRepresentable {
    let url: URL
    let model: WebLoginModel
    let log: AppLog
    let onLandedDashboard: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, log: log, onLandedDashboard: onLandedDashboard)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        context.coordinator.lastReloadToken = model.reloadToken
        log.log("LOGIN: initial load \(url.absoluteString)")
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        let token = model.reloadToken
        guard context.coordinator.lastReloadToken != token else { return }
        context.coordinator.lastReloadToken = token
        log.log("LOGIN: retry load \(url.absoluteString)")
        uiView.load(URLRequest(url: url))
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onLandedDashboard: () -> Void
        private let model: WebLoginModel
        private let log: AppLog
        private var notified = false
        var lastReloadToken = 0

        init(model: WebLoginModel, log: AppLog, onLandedDashboard: @escaping () -> Void) {
            self.model = model
            self.log = log
            self.onLandedDashboard = onLandedDashboard
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            log.log("LOGIN: start \(webView.url?.absoluteString ?? "nil")")
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            log.log("LOGIN: commit \(webView.url?.absoluteString ?? "nil")")
            if model.errorMessage != nil { model.errorMessage = nil }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            log.log("LOGIN: finish \(webView.url?.absoluteString ?? "nil")")
            if model.errorMessage != nil { model.errorMessage = nil }
            guard !notified, let path = webView.url?.path else { return }
            if path.hasPrefix("/dashboard") || path.hasPrefix("/copilot") {
                notified = true
                onLandedDashboard()
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleFailure(webView, error, phase: "provisional")
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleFailure(webView, error, phase: "navigation")
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            log.log("LOGIN: web content process terminated, reload")
            webView.reload()
        }

        private func handleFailure(_ webView: WKWebView, _ error: Error, phase: String) {
            let ns = error as NSError
            // -999 (cancelled) / 102 (frame load interrupted) fire on redirects and superseded navigations, not real failures.
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
            if ns.domain == WKError.errorDomain && ns.code == 102 { return } // frame load interrupted (superseded navigation)
            let target = webView.url?.absoluteString ?? "nil"
            log.log("LOGIN: fail(\(phase)) \(target) \(ns.domain) \(ns.code) \(ns.localizedDescription)")
            model.errorMessage = "\(ns.localizedDescription)（\(ns.domain) \(ns.code)）"
        }
    }
}
