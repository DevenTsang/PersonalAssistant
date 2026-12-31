import Foundation
import WebKit
import SwiftUI

@MainActor
final class SessionAuth: ObservableObject {
    private static let service = "com.deven.personalassistant.session"
    private static let account = "cookie"
    private static let userAccount = "userId"

    private let log: AppLog

    @Published var cookieHeader: String = ""
    @Published var userId: String = ""
    @Published var summary: String = "未登录"

    init(log: AppLog) {
        self.log = log
        if let data = KeychainStore.load(service: Self.service, account: Self.account),
           let saved = String(data: data, encoding: .utf8), !saved.isEmpty {
            cookieHeader = saved
            summary = Self.describe(saved)
        }
        if let data = KeychainStore.load(service: Self.service, account: Self.userAccount),
           let saved = String(data: data, encoding: .utf8), !saved.isEmpty {
            userId = saved
        }
        log.log("AUTH: init loggedIn=\(!cookieHeader.isEmpty) user=\(userId.isEmpty ? "none" : userId)")
    }

    // M1.7.22: persist the real Keycloak account's platform user_id (resolved from the signed-in dashboard page).
    func captureCookies(resolvedUserId: String = "") async {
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
        var resolved = resolvedUserId.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolved.isEmpty { resolved = userId }
        if resolved.isEmpty {
            if let fetched = await Self.fetchUserId(cookie: header, log: log) {
                resolved = fetched
            } else {
                log.log("AUTH: user resolve failed at login, keep legacy fallback")
            }
        }
        cookieHeader = header
        _ = KeychainStore.save(Data(header.utf8), service: Self.service, account: Self.account)
        if !resolved.isEmpty {
            userId = resolved
            _ = KeychainStore.save(Data(resolved.utf8), service: Self.service, account: Self.userAccount)
            log.log("AUTH: captured session user=\(resolved)")
        }
        summary = Self.describe(header)
    }

    // Legacy installs (cookie stored without userId) fetch the identity once from /dashboard/workroom.
    private var resolveTask: Task<String?, Never>?
    private var resolveGeneration = 0

    func resolveUserIdIfNeeded() async {
        guard !cookieHeader.isEmpty, userId.isEmpty else { return }
        let task: Task<String?, Never>
        let gen: Int
        if let existing = resolveTask {
            task = existing
            gen = resolveGeneration
        } else {
            resolveGeneration += 1
            gen = resolveGeneration
            let cookie = cookieHeader
            let log = self.log
            task = Task { await Self.fetchUserId(cookie: cookie, log: log) }
            resolveTask = task
        }
        let id = await task.value
        if resolveGeneration == gen { resolveTask = nil }
        guard let id, !id.isEmpty, userId.isEmpty else { return }
        userId = id
        _ = KeychainStore.save(Data(id.utf8), service: Self.service, account: Self.userAccount)
        log.log("AUTH: user resolved id=\(id)")
    }

    private static func fetchUserId(cookie: String, log: AppLog) async -> String? {
        guard let url = URL(string: AppCoordinator.baseURL + "/dashboard/workroom") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard status == 200, let html = String(data: data, encoding: .utf8) else {
                log.log("AUTH: user resolve HTTP \(status)")
                return nil
            }
            if let id = parseDashboardUser(html) { return id }
            log.log("AUTH: user resolve parse failed len=\(html.count)")
            return nil
        } catch {
            let ns = error as NSError
            log.log("AUTH: user resolve error \(ns.domain) \(ns.code) \(ns.localizedDescription)")
            return nil
        }
    }

    static func parseDashboardUser(_ html: String) -> String? {
        let patterns = [
            "id=\"mateHelp\"[^>]*data-user=\"([^\"]+)\"",
            "data-user=\"([^\"]+)\"[^>]*id=\"mateHelp\"",
        ]
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let match = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range(at: 1), in: html) else { continue }
            let decoded = String(html[range])
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&#34;", with: "\"")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !decoded.isEmpty { return decoded }
        }
        return nil
    }

    func clear() {
        cookieHeader = ""
        userId = ""
        KeychainStore.delete(service: Self.service, account: Self.account)
        KeychainStore.delete(service: Self.service, account: Self.userAccount)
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
    let onLandedDashboard: (String) -> Void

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
        let onLandedDashboard: (String) -> Void
        private let model: WebLoginModel
        private let log: AppLog
        private var notified = false
        var lastReloadToken = 0

        init(model: WebLoginModel, log: AppLog, onLandedDashboard: @escaping (String) -> Void) {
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
                webView.evaluateJavaScript("(function(){var e=document.getElementById('mateHelp');return e?(e.getAttribute('data-user')||''):'';})()") { [weak self] result, error in
                    guard let self else { return }
                    if let error {
                        let ns = error as NSError
                        self.log.log("LOGIN: user JS error \(ns.domain) \(ns.code)")
                    }
                    let uid = ((result as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    self.log.log("LOGIN: landed user=\(uid.isEmpty ? "none" : uid)")
                    self.onLandedDashboard(uid)
                }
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
