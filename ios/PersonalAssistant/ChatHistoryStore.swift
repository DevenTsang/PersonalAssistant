import Foundation

struct ChatHistoryResult {
    let sessionId: String
    let turns: [ChatTurn]
}

enum ChatHistoryParser {
    static func turns(from events: [[String: Any]]) -> [ChatTurn] {
        var result: [ChatTurn] = []
        for event in events {
            if event["partial"] as? Bool == true { continue }
            let author = event["author"] as? String ?? ""
            guard !author.isEmpty else { continue }
            guard let content = event["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else { continue }
            var text = ""
            for part in parts {
                if part["thought"] as? Bool == true { continue }
                if part["functionCall"] != nil || part["functionResponse"] != nil { continue }
                if let t = part["text"] as? String { text += t }
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if author == "user" {
                result.append(ChatTurn(role: .user, text: trimmed))
            } else if let last = result.indices.last, result[last].role == .assistant {
                result[last].text += "\n\n" + trimmed
            } else {
                result.append(ChatTurn(role: .assistant, text: trimmed))
            }
        }
        return result
    }
}

enum ChatHistoryStore {
    // M1.7.31: shrink limit_turns on retry (large sessions stall the server-side GET) and log per-attempt timing.
    private static let attemptLimits = [50, 12, 4]

    static func fetch(baseURL: String, cookie: String, userId: String, sessionId: String, log: AppLog) async -> ChatHistoryResult? {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encoded = userId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? userId
        let sid = sessionId
        guard !sid.isEmpty else {
            log.log("HISTORY: empty fixed sessionId")
            return nil
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        for (attempt, limit) in attemptLimits.enumerated() {
            guard let url = URL(string: base + "/apps/Personal_Assistant/users/\(encoded)/sessions/\(sid)?view=compact&limit_turns=\(limit)") else {
                log.log("HISTORY: invalid session URL")
                return nil
            }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.timeoutInterval = 20
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
            let t0 = Date()
            do {
                let (data, response) = try await session.data(for: req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                log.log("HISTORY: GET session HTTP \(status) bytes=\(data.count) ms=\(ms) limit=\(limit) attempt=\(attempt + 1) sessionId=\(sid.prefix(12))…")
                if status == 404 {
                    log.log("HISTORY: fixed session not created yet")
                    return nil
                }
                guard status == 200 else {
                    if attempt + 1 < attemptLimits.count, !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        continue
                    }
                    break
                }
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let events = obj["events"] as? [[String: Any]] else {
                    log.log("HISTORY: invalid session payload")
                    return nil
                }
                let turns = ChatHistoryParser.turns(from: events)
                log.log("HISTORY: parsed events=\(events.count) turns=\(turns.count)")
                return ChatHistoryResult(sessionId: sid, turns: turns)
            } catch {
                let ns = error as NSError
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                log.log("HISTORY: fetch error \(ns.domain) \(ns.code) \(ns.localizedDescription) ms=\(ms) limit=\(limit) attempt=\(attempt + 1)")
                if attempt + 1 < attemptLimits.count, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }
                break
            }
        }
        await probeReachability(base: base, session: session, log: log)
        return nil
    }

    // M1.7.31 diagnostic: unauthenticated small GET to tell phone→platform transport health from session-endpoint health.
    private static func probeReachability(base: String, session: URLSession, log: AppLog) async {
        guard let url = URL(string: base + "/login") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        let t0 = Date()
        do {
            let (data, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            log.log("HISTORY: probe /login HTTP \(status) bytes=\(data.count) ms=\(ms)")
        } catch {
            let ns = error as NSError
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            log.log("HISTORY: probe /login error \(ns.domain) \(ns.code) ms=\(ms)")
        }
    }
}
