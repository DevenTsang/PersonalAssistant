import Foundation
import Network
import Darwin

final class LogHTTPServer {
    private let log: AppLog
    private let port: UInt16
    private let queue = DispatchQueue(label: "com.deven.personalassistant.log.http")
    private var listener: NWListener?
    private(set) var isRunning = false
    var turnsProvider: (() -> [[String: Any]])?

    init(log: AppLog, port: UInt16 = 8787) {
        self.log = log
        self.port = port
    }

    func start() throws {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "LogHTTPServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid port"])
        }
        let l = try NWListener(using: .tcp, on: nwPort)
        l.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.isRunning = true
                self.log.log("LOGHTTP: tcp (dual-stack) listening on port \(self.port)")
            case .failed(let error):
                self.isRunning = false
                self.log.log("LOGHTTP: failed \(error.localizedDescription)")
            case .cancelled:
                self.isRunning = false
            default:
                break
            }
        }
        l.start(queue: queue)
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let firstLine = request.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let rawPath = parts.count > 1 ? String(parts[1]) : "/"
            let path = rawPath.split(separator: "?").first.map(String.init) ?? "/"
            self.respond(path: path, to: connection)
        }
    }

    private func respond(path: String, to connection: NWConnection) {
        if path == "/" || path == "/index.html" {
            let files = log.allLogFiles
            let rows = files.map { url -> String in
                let name = url.lastPathComponent
                let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
                return "<li><a href=\"/download/\(encoded)\">\(name)</a></li>"
            }.joined()
            let html = """
            <!doctype html><meta charset="utf-8"><title>PersonalAssistant Logs</title>
            <h3>PersonalAssistant Logs</h3>
            <p><a href="/latest">下载最新日志 (/latest)</a></p>
            <p><a href="/turns">当前对话原文 (/turns)</a></p>
            <ul>\(rows)</ul>
            <p>Files App: 我的 iPhone → PersonalAssistant → Logs</p>
            """
            send(connection, status: "200 OK", type: "text/html; charset=utf-8", body: Data(html.utf8), attachment: false)
            return
        }
        if path == "/turns" {
            let turns = turnsProvider?() ?? []
            let data = (try? JSONSerialization.data(withJSONObject: turns, options: [.prettyPrinted, .sortedKeys])) ?? Data("[]".utf8)
            send(connection, status: "200 OK", type: "application/json; charset=utf-8", body: data, attachment: false)
            return
        }
        if path == "/latest" {
            guard let data = try? Data(contentsOf: log.latestLogURL) else {
                send(connection, status: "404 Not Found", type: "text/plain; charset=utf-8", body: Data("no log".utf8), attachment: false)
                return
            }
            send(connection, status: "200 OK", type: "text/plain; charset=utf-8", body: data, attachment: true)
            return
        }
        if path.hasPrefix("/download/") {
            let rawName = String(path.dropFirst("/download/".count))
            let name = rawName.removingPercentEncoding ?? rawName
            guard name == name.components(separatedBy: "/").last, name.hasPrefix("app-"), name.hasSuffix(".log"),
                  let url = log.allLogFiles.first(where: { $0.lastPathComponent == name }),
                  let data = try? Data(contentsOf: url) else {
                send(connection, status: "404 Not Found", type: "text/plain; charset=utf-8", body: Data("not found".utf8), attachment: false)
                return
            }
            send(connection, status: "200 OK", type: "text/plain; charset=utf-8", body: data, attachment: true)
            return
        }
        send(connection, status: "404 Not Found", type: "text/plain; charset=utf-8", body: Data("not found".utf8), attachment: false)
    }

    private func send(_ connection: NWConnection, status: String, type: String, body: Data, attachment: Bool) {
        let disposition = attachment ? "Content-Disposition: attachment; filename=\"pa-logs.txt\"\r\n" : ""
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(disposition)Connection: close\r\nCache-Control: no-store\r\n\r\n"
        var out = Data(header.utf8)
        out.append(body)
        connection.send(content: out, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    static func localIPAddress() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            guard let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: interface.ifa_name)
            if name == "lo0" { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostname)
                if name == "en0" { return ip }
                if address == nil { address = ip }
            }
        }
        return address
    }

    static func localIPv6Address() -> String? {
        var result: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            guard let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET6) else { continue }
            if (Int32(interface.ifa_flags) & IFF_LOOPBACK) != 0 { continue }
            let name = String(cString: interface.ifa_name)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostname)
                if ip.lowercased().hasPrefix("fe80") { continue }
                if name == "en0" { return ip }
                if result == nil { result = ip }
            }
        }
        return result
    }
}
