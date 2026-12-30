import Foundation

// M1.7.5: TTS-only polyphone normalization. Readings come from
//   (1) the MIT phrase lexicon (phrase-pinyin-data, non-primary word readings),
//   (2) the polyphonic surname + title rule (曾总 / 曾老师 / 老曾 ...),
//   (3) the on-device g2pS-1M ONNX model for everything else.
// A character whose reading differs from its default (primary) reading is replaced by a same-syllable
// (single-reading / same-primary) homophone character, so the system voice pronounces it deterministically.
// Display text is never touched. Called only from VoiceEngine's ttsQueue.
final class TTSPronunciation {
    static let shared = TTSPronunciation()
    var log: AppLog?

    private let titles: [String] = [
        "总经理", "总", "董", "董事长", "经理", "先生", "女士", "小姐", "太太", "老师", "医生", "大夫",
        "律师", "师傅", "师父", "主任", "局长", "校长", "书记", "部长", "处长", "科长", "队长", "主席",
        "总裁", "老板", "哥", "姐", "叔", "姨", "教授", "博士", "警官", "法官", "政委", "院长",
        "馆长", "台长", "总监", "组长", "班长", "社长", "所长", "厂长", "站长", "会长", "秘书长", "教练",
    ]
    private let surnamePrefixes: Set<Character> = ["老", "小", "阿", "姓"]
    private var errorLogged = false

    func preload() {
        let model = G2PModel.shared
        model.preload()
        if let err = model.loadError, !errorLogged {
            errorLogged = true
            log?.log("TTS: g2p preload error \(err)")
        }
    }

    func normalized(_ text: String) -> (text: String, marks: Int, src: String)? {
        let model = G2PModel.shared
        model.ensureLoaded()
        if let err = model.loadError, !errorLogged {
            errorLogged = true
            log?.log("TTS: g2p load error \(err)")
        }
        var chars = Array(text.prefix(128))
        guard !chars.isEmpty, !model.poly2id.isEmpty else { return nil }
        var polyPositions = Set<Int>()
        for (i, c) in chars.enumerated() where model.poly2id[c] != nil { polyPositions.insert(i) }
        guard !polyPositions.isEmpty else { return nil }

        var resolved: [Int: String] = [:]
        var nLex = 0
        var nRule = 0
        var nModel = 0

        // 1. phrase lexicon (longest match, non-overlapping)
        var i = 0
        while i < chars.count {
            if let (len, syls) = model.matchPhrase(chars, at: i) {
                for (off, py) in syls {
                    let pos = i + off
                    if polyPositions.contains(pos), resolved[pos] == nil {
                        resolved[pos] = py
                        nLex += 1
                    }
                }
                i += len
            } else {
                i += 1
            }
        }

        // 2. polyphonic surname rule
        for pos in polyPositions.sorted() where resolved[pos] == nil {
            if let py = surnameReading(model, chars: chars, at: pos) {
                resolved[pos] = py
                nRule += 1
            }
        }

        // 3. neural model for remaining polyphonic characters
        if resolved.count < polyPositions.count {
            if let preds = model.predict(text) {
                var predMap: [Int: String] = [:]
                for p in preds { predMap[p.pos] = p.pinyin }
                for pos in polyPositions where resolved[pos] == nil {
                    if let py = predMap[pos] {
                        resolved[pos] = py
                        nModel += 1
                    }
                }
            } else if let err = model.loadError, !errorLogged {
                errorLogged = true
                log?.log("TTS: g2p unavailable \(err)")
            }
        }

        // 4. inject via homophone replacement when the reading differs from the default reading
        var marks = 0
        for (pos, py) in resolved {
            guard pos < chars.count else { continue }
            let c = chars[pos]
            if c == "一" || c == "不" { continue }
            if let primary = model.polyPrimary[c], primary == py { continue }
            if let repl = model.homophones[py], repl != c {
                chars[pos] = repl
                marks += 1
            }
        }
        guard marks > 0 else { return nil }
        let src: String
        if nModel > 0 && (nLex > 0 || nRule > 0) {
            src = "mixed"
        } else if nRule > 0 && nLex > 0 {
            src = "lex+rule"
        } else if nRule > 0 {
            src = "rule"
        } else if nLex > 0 {
            src = "lex"
        } else {
            src = "model"
        }
        return (String(chars), marks, src)
    }

    private func surnameReading(_ model: G2PModel, chars: [Character], at i: Int) -> String? {
        guard let syl = model.surnamePinyin[chars[i]] else { return nil }
        if i > 0, surnamePrefixes.contains(chars[i - 1]) { return syl }
        guard i + 1 < chars.count else { return nil }
        let next = chars[i + 1]
        let rest = String(chars[(i + 1)...])
        for title in titles where next == title.first {
            if rest.hasPrefix(title) { return syl }
        }
        return nil
    }
}
