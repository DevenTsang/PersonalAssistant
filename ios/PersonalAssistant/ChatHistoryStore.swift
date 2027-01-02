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
    static func fetch(baseURL: String, cookie: String, userId: String, sessionId: String, log: AppLog) async -> ChatHistoryResult? {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encoded = userId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? userId
        let sid = sessionId
        guard !sid.isEmpty else {
            log.log("HISTORY: empty fixed sessionId")
            return nil
        }
        guard let url = URL(string: base + "/apps/Personal_Assistant/users/\(encoded)/sessions/\(sid)?view=compact&limit_turns=50") else {
            log.log("HISTORY: invalid session URL")
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        // M1.7.30: one retry (1 s) for transient network drops (e.g. -1005 on IPv6-only path).
        for attempt in 0..<2 {
            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                log.log("HISTORY: GET session HTTP \(status) user=\(userId) sessionId=\(sid.prefix(12))… attempt=\(attempt + 1)")
                if status == 404 {
                    log.log("HISTORY: fixed session not created yet")
                    return nil
                }
                if status != 200 {
                    if attempt == 0 {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        continue
                    }
                    return nil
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
                log.log("HISTORY: fetch error \(ns.domain) \(ns.code) \(ns.localizedDescription) attempt=\(attempt + 1)")
                if attempt == 0, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }
                return nil
            }
        }
        return nil
    }
}
