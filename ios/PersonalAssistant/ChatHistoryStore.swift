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
        var sid = sessionId
        if sid.isEmpty {
            guard let latest = await fetchLatestSessionId(base: base, encodedUser: encoded, cookie: cookie, log: log) else {
                log.log("HISTORY: no server session found")
                return nil
            }
            sid = latest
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
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            log.log("HISTORY: GET session HTTP \(status) sessionId=\(sid.prefix(8))…")
            guard status == 200 else { return nil }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let events = obj["events"] as? [[String: Any]] else {
                log.log("HISTORY: invalid session payload")
                return nil
            }
            let turns = ChatHistoryParser.turns(from: events)
            log.log("HISTORY: parsed events=\(events.count) turns=\(turns.count)")
            return ChatHistoryResult(sessionId: sid, turns: turns)
        } catch {
            log.log("HISTORY: fetch error \(error.localizedDescription)")
            return nil
        }
    }

    private static func fetchLatestSessionId(base: String, encodedUser: String, cookie: String, log: AppLog) async -> String? {
        guard let url = URL(string: base + "/apps/Personal_Assistant/users/\(encodedUser)/sessions") else {
            log.log("HISTORY: invalid sessions URL")
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(cookie, forHTTPHeaderField: "Cookie")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            log.log("HISTORY: GET sessions HTTP \(status)")
            guard status == 200 else { return nil }
            var items: [[String: Any]] = []
            if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                items = arr
            } else if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let arr = obj["sessions"] as? [[String: Any]] {
                items = arr
            }
            let best = items.compactMap { item -> (String, Double)? in
                guard let id = item["id"] as? String, !id.isEmpty else { return nil }
                let ts = (item["lastUpdateTime"] as? NSNumber)?.doubleValue ?? 0
                return (id, ts)
            }.max { $0.1 < $1.1 }
            if let best {
                log.log("HISTORY: latest sessionId=\(best.0.prefix(8))…")
                return best.0
            }
            return nil
        } catch {
            log.log("HISTORY: list error \(error.localizedDescription)")
            return nil
        }
    }
}
