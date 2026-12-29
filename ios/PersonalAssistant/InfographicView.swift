import SwiftUI
import WebKit

struct InfographicRenderError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

actor InfographicRenderer {
    static let shared = InfographicRenderer()

    private var cache: [String: String] = [:]
    private var cacheOrder: [String] = []
    private let cacheLimit = 32
    private var inFlight: [String: Task<String, Error>] = [:]
    private var activeSlots = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let maxConcurrent = 2

    func render(dsl: String, width: Int, cookieHeader: String, baseURL: String) async throws -> String {
        let clamped = min(max(width, 240), 2000)
        let key = "\(clamped)|\(dsl)"
        if let hit = cache[key] {
            return hit
        }
        if let running = inFlight[key] {
            return try await running.value
        }

        let task = Task<String, Error> {
            try await Self.request(dsl: dsl, width: clamped, cookieHeader: cookieHeader, baseURL: baseURL)
        }
        inFlight[key] = task
        await acquireSlot()
        defer {
            releaseSlot()
            inFlight[key] = nil
        }
        do {
            let svg = try await task.value
            store(key: key, svg: svg)
            return svg
        } catch {
            throw error
        }
    }

    private func store(key: String, svg: String) {
        if cache[key] == nil {
            cacheOrder.append(key)
        }
        cache[key] = svg
        while cacheOrder.count > cacheLimit {
            let oldest = cacheOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }

    private func acquireSlot() async {
        if activeSlots < maxConcurrent {
            activeSlots += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func releaseSlot() {
        if waiters.isEmpty {
            activeSlots = max(0, activeSlots - 1)
        } else {
            let next = waiters.removeFirst()
            next.resume()
        }
    }

    private static func request(dsl: String, width: Int, cookieHeader: String, baseURL: String) async throws -> String {
        guard let url = URL(string: baseURL + "/copilot-infographic/render") else {
            throw InfographicRenderError(message: "信息图渲染地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        let body: [String: Any] = [
            "dsl": dsl,
            "theme": "dark",
            "width": width,
            "format": "svg",
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 {
                throw InfographicRenderError(message: "登录已失效，请重新登录")
            }
            let payload = try? JSONDecoder().decode(RenderPayload.self, from: data)
            if (200..<300).contains(status), let svg = payload?.svg, !svg.isEmpty {
                return svg
            }
            let message: String
            switch status {
            case 413:
                message = "信息图内容过大"
            case 422:
                message = "信息图语法无效"
            case 503:
                message = "信息图渲染服务繁忙"
            case 504:
                message = "信息图渲染超时"
            default:
                message = payload?.error ?? "信息图渲染失败（HTTP \(status)）"
            }
            throw InfographicRenderError(message: message)
        } catch let error as InfographicRenderError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw InfographicRenderError(message: "信息图渲染超时")
        } catch {
            throw InfographicRenderError(message: "信息图渲染失败：\(error.localizedDescription)")
        }
    }

    private struct RenderPayload: Decodable {
        let svg: String?
        let error: String?
    }
}

enum InfographicSVGSize {
    static func aspectRatio(for svg: String) -> CGFloat {
        let tag = svgHeaderTag(svg) ?? ""
        if let width = numberAttribute("width", in: tag),
           let height = numberAttribute("height", in: tag),
           width > 0, height > 0 {
            return clamp(width / height)
        }
        if let viewBox = match("viewBox\\s*=\\s*[\"']([^\"']+)[\"']", in: tag) {
            let parts = viewBox.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\n" || $0 == "\t" }).compactMap { Double($0) }
            if parts.count >= 4, parts[2] > 0, parts[3] > 0 {
                return clamp(CGFloat(parts[2] / parts[3]))
            }
        }
        return 0.75
    }

    private static func clamp(_ value: CGFloat) -> CGFloat {
        min(max(value, 0.2), 4.0)
    }

    private static func svgHeaderTag(_ svg: String) -> String? {
        guard let start = svg.range(of: "<svg", options: .caseInsensitive),
              let end = svg.range(of: ">", range: start.lowerBound..<svg.endIndex) else {
            return nil
        }
        return String(svg[start.lowerBound..<end.upperBound])
    }

    private static func numberAttribute(_ name: String, in tag: String) -> Double? {
        guard let raw = match("\\b\(name)\\s*=\\s*[\"']([0-9.]+)(?:px)?[\"']", in: tag) else { return nil }
        return Double(raw)
    }

    private static func match(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let result = regex.firstMatch(in: text, options: [], range: range),
              result.numberOfRanges > 1,
              let swiftRange = Range(result.range(at: 1), in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }
}

struct InfographicSegmentView: View {
    @EnvironmentObject var app: AppCoordinator
    let dsl: String
    let isComplete: Bool
    @State private var phase: Phase = .loading
    @State private var showFullScreen = false

    private enum Phase {
        case loading
        case loaded(String)
        case failed(String)
    }

    private var columnWidth: CGFloat {
        UIScreen.main.bounds.width - 36
    }

    private var renderWidth: Int {
        min(max(Int(columnWidth), 240), 2000)
    }

    var body: some View {
        Group {
            switch phase {
            case .loading:
                loadingView
            case .loaded(let svg):
                loadedView(svg)
            case .failed(let message):
                fallbackView(message: message)
            }
        }
        .task(id: "\(renderWidth)|\(isComplete)|\(dsl.hashValue)") {
            await load()
        }
        .fullScreenCover(isPresented: $showFullScreen) {
            if case .loaded(let svg) = phase {
                InfographicFullScreenView(svg: svg)
                    .presentationBackground(.clear)
            }
        }
    }

    private var loadingView: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .tint(MateTheme.accent)
            Text("正在绘制信息图…")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.62))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }

    private func loadedView(_ svg: String) -> some View {
        let ratio = InfographicSVGSize.aspectRatio(for: svg)
        let renderedHeight = columnWidth / max(ratio, 0.01)
        return VStack(alignment: .leading, spacing: 6) {
            InfographicWebView(svg: svg, interactive: false)
                .aspectRatio(ratio, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture {
                    showFullScreen = true
                }
            if renderedHeight > 600 {
                Text("轻点查看大图")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.42))
            }
        }
    }

    private func fallbackView(message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("信息图渲染失败：\(message)", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(dsl)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.72))
                    .textSelection(.enabled)
                    .padding(10)
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.05))
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @MainActor
    private func load() async {
        phase = .loading
        if !isComplete {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled { return }
        }
        do {
            let svg = try await InfographicRenderer.shared.render(
                dsl: dsl,
                width: renderWidth,
                cookieHeader: app.auth.cookieHeader,
                baseURL: AppCoordinator.baseURL
            )
            if Task.isCancelled { return }
            phase = .loaded(svg)
        } catch {
            if Task.isCancelled { return }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            phase = .failed(message)
        }
    }
}

struct InfographicWebView: UIViewRepresentable {
    let svg: String
    var interactive: Bool = false
    var centered: Bool = false
    var aspectRatio: CGFloat = 0.75
    var onTapOutside: (() -> Void)? = nil

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var loadedHTML: String?
        var onTapOutside: (() -> Void)?
        var aspectRatio: CGFloat = 0.75
        var isInteractive = false

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard isInteractive, let onTapOutside, let scrollView = gesture.view as? UIScrollView else { return }
            let point = gesture.location(in: scrollView)
            let bounds = scrollView.bounds
            let availableW = bounds.width - 32
            let availableH = bounds.height - 136
            guard availableW > 0, availableH > 0 else { return }
            let ratio = max(aspectRatio, 0.01)
            let width = min(availableW, availableH * ratio)
            let height = width / ratio
            let base = CGRect(
                x: (bounds.width - width) / 2,
                y: 24 + (availableH - height) / 2,
                width: width,
                height: height
            )
            let zoom = scrollView.zoomScale
            let offset = scrollView.contentOffset
            let displayed = CGRect(
                x: base.minX * zoom - offset.x,
                y: base.minY * zoom - offset.y,
                width: base.width * zoom,
                height: base.height * zoom
            )
            if !displayed.insetBy(dx: -2, dy: -2).contains(point) {
                onTapOutside()
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isUserInteractionEnabled = interactive
        webView.scrollView.isScrollEnabled = interactive
        if interactive {
            webView.scrollView.minimumZoomScale = 1
            webView.scrollView.maximumZoomScale = 4
            webView.scrollView.bouncesZoom = true
        }
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        webView.scrollView.addGestureRecognizer(tap)
        context.coordinator.onTapOutside = onTapOutside
        context.coordinator.aspectRatio = aspectRatio
        context.coordinator.isInteractive = interactive
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        webView.isUserInteractionEnabled = interactive
        webView.scrollView.isScrollEnabled = interactive
        context.coordinator.onTapOutside = onTapOutside
        context.coordinator.aspectRatio = aspectRatio
        context.coordinator.isInteractive = interactive
        let html = Self.html(svg: svg, interactive: interactive, centered: centered, aspectRatio: aspectRatio)
        if context.coordinator.loadedHTML != html {
            context.coordinator.loadedHTML = html
            webView.loadHTMLString(html, baseURL: nil)
        }
    }

    static func html(svg: String, interactive: Bool, centered: Bool = false, aspectRatio: CGFloat = 0.75) -> String {
        let viewport = interactive
            ? "width=device-width, initial-scale=1, maximum-scale=4, user-scalable=yes"
            : "width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no"
        let css: String
        let bodyHTML: String
        if interactive && centered {
            let ratioText = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), Double(aspectRatio))
            css = "html,body{margin:0;padding:0;width:100%;height:100%;background:transparent;overflow:hidden;}.stage{width:100%;height:100%;display:flex;align-items:center;justify-content:center;padding:24px 16px 112px;box-sizing:border-box;}.frame{width:min(100%, calc((100vh - 136px) * \(ratioText)));aspect-ratio: \(ratioText);max-width:100%;max-height:100%;}.frame>svg{display:block;width:100%;height:100%;}"
            bodyHTML = "<div class=\"stage\"><div class=\"frame\">\(svg)</div></div>"
        } else if interactive {
            css = "html,body{margin:0;padding:0;background:transparent;overflow:auto;}svg{display:block;width:100%;height:auto;max-width:100%;}"
            bodyHTML = svg
        } else {
            css = "html,body{margin:0;padding:0;background:transparent;overflow:hidden;}svg{display:block;width:100%;height:auto;max-width:100%;}"
            bodyHTML = svg
        }
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="\(viewport)">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:;">
        <style>\(css)</style></head><body>\(bodyHTML)</body></html>
        """
    }
}

struct InfographicFullScreenView: View {
    let svg: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let ratio = InfographicSVGSize.aspectRatio(for: svg)
        ZStack {
            InfographicWebView(svg: svg, interactive: true, centered: true, aspectRatio: ratio, onTapOutside: { dismiss() })
                .ignoresSafeArea()
            VStack {
                Spacer()
                FullScreenCloseButton {
                    dismiss()
                }
                .padding(.bottom, 12)
            }
        }
        .preferredColorScheme(.dark)
    }
}
