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

struct WebLoginView: UIViewRepresentable {
    let url: URL
    let onLandedDashboard: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onLandedDashboard: onLandedDashboard)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onLandedDashboard: () -> Void
        private var notified = false

        init(onLandedDashboard: @escaping () -> Void) {
            self.onLandedDashboard = onLandedDashboard
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !notified, let path = webView.url?.path else { return }
            if path.hasPrefix("/dashboard") || path.hasPrefix("/copilot") {
                notified = true
                onLandedDashboard()
            }
        }
    }
}
