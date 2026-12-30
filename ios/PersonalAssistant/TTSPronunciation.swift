import Foundation

// M1.7.4: TTS-only polyphone annotation. Builds SSML with <phoneme alphabet="pinyin"> for dictionary words and
// polyphonic surnames so the on-device zh voice reads them deterministically instead of guessing from context.
// Display text is never touched. Called only from VoiceEngine's ttsQueue (serial).
final class TTSPronunciation {
    static let shared = TTSPronunciation()

    private var phrases: [String: [(Int, String)]] = [:]
    private var maxPhraseLength = 2
    private var surnames: [Character: String] = [:]
    private var loaded = false

    // Title words that turn a preceding polyphonic surname into a person's name (曾总 -> zeng1 zong3).
    private static let titles: [String] = [
        "总经理", "总", "董", "董事长", "经理", "先生", "女士", "小姐", "太太", "老师", "医生", "大夫",
        "律师", "师傅", "师父", "主任", "局长", "校长", "书记", "部长", "处长", "科长", "队长", "主席",
        "总裁", "老板", "哥", "姐", "叔", "姨", "教授", "博士", "警官", "法官", "政委", "院长",
        "馆长", "台长", "总监", "组长", "班长", "社长", "所长", "厂长", "站长", "会长", "秘书长", "教练",
    ]
    private static let surnamePrefixes: Set<Character> = ["老", "小", "阿", "姓"]

    func ssml(for text: String) -> (ssml: String, marks: Int)? {
        ensureLoaded()
        let chars = Array(text)
        guard !chars.isEmpty else { return nil }
        var marks: [Int: String] = [:]
        var i = 0
        while i < chars.count {
            if let (length, syls) = matchPhrase(chars, at: i) {
                for (off, syl) in syls { marks[i + off] = syl }
                i += length
                continue
            }
            if let syl = surnameReading(chars, at: i) { marks[i] = syl }
            i += 1
        }
        guard !marks.isEmpty else { return nil }
        var out = "<speak>"
        out.reserveCapacity(text.count * 3)
        for (idx, ch) in chars.enumerated() {
            let esc = Self.escape(ch)
            if let syl = marks[idx] {
                out += "<phoneme alphabet=\"pinyin\" ph=\"\(syl)\">\(esc)</phoneme>"
            } else {
                out += esc
            }
        }
        out += "</speak>"
        return (out, marks.count)
    }

    private func matchPhrase(_ chars: [Character], at i: Int) -> (Int, [(Int, String)])? {
        let maxL = min(maxPhraseLength, chars.count - i)
        if maxL < 2 { return nil }
        var l = maxL
        while l >= 2 {
            let word = String(chars[i..<(i + l)])
            if let syls = phrases[word] { return (l, syls) }
            l -= 1
        }
        return nil
    }

    private func surnameReading(_ chars: [Character], at i: Int) -> String? {
        guard let syl = surnames[chars[i]] else { return nil }
        if i > 0, Self.surnamePrefixes.contains(chars[i - 1]) { return syl }
        guard i + 1 < chars.count else { return nil }
        let next = chars[i + 1]
        let rest = String(chars[(i + 1)...])
        for title in Self.titles where next == title.first {
            if rest.hasPrefix(title) { return syl }
        }
        return nil
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        let bundle = Bundle.main
        let base = bundle.resourceURL?.appendingPathComponent("Pronunciation")
        if let base, let text = try? String(contentsOf: base.appendingPathComponent("polyphone.tsv"), encoding: .utf8) {
            for line in text.split(separator: "\n") {
                if line.hasPrefix("#") { continue }
                let parts = line.split(separator: "\t")
                guard parts.count == 2 else { continue }
                let word = String(parts[0])
                guard word.count > 1 else { continue }
                var arr: [(Int, String)] = []
                for p in parts[1].split(separator: ",") {
                    let kv = p.split(separator: ":")
                    guard kv.count == 2, let idx = Int(kv[0]), idx < word.count else { continue }
                    arr.append((idx, String(kv[1])))
                }
                guard !arr.isEmpty else { continue }
                phrases[word] = arr
                if word.count > maxPhraseLength { maxPhraseLength = word.count }
            }
        }
        if let base, let text = try? String(contentsOf: base.appendingPathComponent("surnames.tsv"), encoding: .utf8) {
            for line in text.split(separator: "\n") {
                if line.hasPrefix("#") { continue }
                let parts = line.split(separator: "\t")
                guard parts.count == 2, let ch = parts[0].first, parts[0].count == 1 else { continue }
                surnames[ch] = String(parts[1])
            }
        }
    }

    private static func escape(_ ch: Character) -> String {
        switch ch {
        case "&": return "&amp;"
        case "<": return "&lt;"
        case ">": return "&gt;"
        default: return String(ch)
        }
    }
}
