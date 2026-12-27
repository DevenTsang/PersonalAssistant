import Foundation

final class SSEProbe {
    private let log: ProbeLog

    init(log: ProbeLog) {
        self.log = log
    }

    private func fmt(_ v: Double) -> String {
        String(format: "%.2f", v)
    }

    func run(baseURL: String, username: String, password: String, message: String, sessionId: String?) async -> String? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: trimmed + "/run_sse") else {
            log.log("SSE: invalid URL \(baseURL)")
            return sessionId
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let basic = Data("\(username):\(password)".utf8).base64EncodedString()
        req.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
        var body: [String: Any] = [
            "app_name": "Personal_Assistant",
            "user_id": "deven",
            "new_message": [
                "role": "user",
                "parts": [["text": message]],
            ],
            "streaming": true,
        ]
        if let sid = sessionId, !sid.isEmpty {
            body["session_id"] = sid
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let t0 = Date()
        var firstPartial: TimeInterval?
        var partialCount = 0
        var finalCount = 0
        var currentSession = sessionId
        log.log("SSE: POST \(url.absoluteString) (session=\(sessionId?.isEmpty == false ? sessionId! : "null"))")

        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: req)
            if let http = response as? HTTPURLResponse {
                log.log("SSE: HTTP \(http.statusCode)")
                if http.statusCode != 200 {
                    log.log("SSE: non-200, stop")
                    return currentSession
                }
            }
            for try await line in bytes.lines {
                guard line.hasPrefix("data:") else { continue }
                let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if payload.isEmpty || payload == "[DONE]" { continue }
                guard let data = payload.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continue
                }
                if let sid = obj["session_id"] as? String, !sid.isEmpty, sid != currentSession {
                    currentSession = sid
                    log.log("SSE: session_id=\(sid)")
                }
                let author = obj["author"] as? String ?? ""
                let partial = obj["partial"] as? Bool ?? false
                if author == "user" { continue }
                var text = ""
                if let content = obj["content"] as? [String: Any],
                   let parts = content["parts"] as? [[String: Any]] {
                    for part in parts {
                        if let t = part["text"] as? String, !t.isEmpty {
                            text += t
                        }
                    }
                }
                // tool events
                if let calls = obj["functionCall"] as? [String: Any], let name = calls["name"] as? String {
                    log.log("SSE: functionCall \(name)")
                }
                if text.isEmpty { continue }
                if partial {
                    partialCount += 1
                    if firstPartial == nil {
                        firstPartial = Date().timeIntervalSince(t0)
                        log.log("SSE: first partial at \(fmt(firstPartial ?? 0))s: \(text.prefix(40))")
                    }
                } else {
                    finalCount += 1
                    log.log("SSE: FINAL[\(finalCount)] at \(fmt(Date().timeIntervalSince(t0)))s: \(text.prefix(120))")
                }
            }
            let total = Date().timeIntervalSince(t0)
            log.log("SSE: done partial=\(partialCount) final=\(finalCount) total=\(fmt(total))s first=\(firstPartial.map { fmt($0) } ?? "-")s")
        } catch {
            log.log("SSE: error \(error.localizedDescription)")
        }
        return currentSession
    }
}
