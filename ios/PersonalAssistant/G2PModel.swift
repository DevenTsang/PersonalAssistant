import Foundation

// M1.7.5: on-device polyphone disambiguation (g2pS-1M exported to ONNX, run through the ONNX Runtime
// already linked by sherpa-onnx) plus the Swift port of its compact lexicon lattice matcher and the
// MIT-derived pinyin tables (chars / homophones / surnames / phrase readings).
// Called only from VoiceEngine's ttsQueue.
final class G2PModel {
    struct Hit {
        let s: Int
        let e: Int
        let l: Int
        let idx: Int
    }

    struct LexItem {
        let s: Int
        let e: Int
        let rid: Int
        let l: Int
        let left: Double
        let right: Double
        let conflict: Double
    }

    static let shared = G2PModel()

    private(set) var loadError: String?
    private var loaded = false
    private var onnx: OpaquePointer?
    private var onnxTried = false

    // meta
    private(set) var labels: [String] = []
    private(set) var label2id: [String: Int] = [:]
    private(set) var poly2id: [Character: Int] = [:]
    private(set) var polyPrimary: [Character: String] = [:]
    private(set) var homophones: [String: Character] = [:]
    private(set) var surnamePinyin: [Character: String] = [:]
    private(set) var phrases: [String: [(Int, String)]] = [:]
    private(set) var maxPhraseLength = 2
    private var vocab: [Character: Int64] = [:]
    private var unkId: Int64 = 1
    private var nLabels = 0
    private var candTable: [UInt8] = [] // nPoly * nLabels
    private var nPoly = 0

    // lexicon.bin (compact lattice)
    private var lexMaxLen = 6
    private var readings: [String] = []
    private var hi: [Int: [UInt64]] = [:]
    private var lo: [Int: [UInt32]] = [:]
    private var off: [Int: [Int32]] = [:]
    private var syl: [Int: [UInt16]] = [:]

    private init() {}

    func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let base = Bundle.main.resourceURL?.appendingPathComponent("Pronunciation") else {
            loadError = "Pronunciation dir missing"
            return
        }
        do {
            try loadMeta(base.appendingPathComponent("g2p_meta.json"))
            loadChars(base.appendingPathComponent("chars.tsv"))
            loadHomophones(base.appendingPathComponent("homophones.tsv"))
            loadSurnames(base.appendingPathComponent("surnames.tsv"))
            loadPhrases(base.appendingPathComponent("polyphone.tsv"))
            try loadLexicon(base.appendingPathComponent("lexicon.bin.b64"))
        } catch {
            loadError = "load failed: \(error.localizedDescription)"
        }
    }

    // MARK: - asset loading

    private func loadMeta(_ url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "G2PModel", code: 1, userInfo: [NSLocalizedDescriptionKey: "bad meta json"])
        }
        unkId = (obj["unk_id"] as? NSNumber)?.int64Value ?? 1
        labels = obj["labels"] as? [String] ?? []
        nLabels = labels.count
        for (i, l) in labels.enumerated() { label2id[l] = i }
        let polyChars = obj["poly_chars"] as? [String] ?? []
        nPoly = polyChars.count
        for (i, c) in polyChars.enumerated() {
            if let ch = c.first { poly2id[ch] = i }
        }
        if let vocabDict = obj["vocab"] as? [String: Any] {
            for (k, v) in vocabDict {
                if let ch = k.first, k.count == 1, let n = v as? NSNumber { vocab[ch] = n.int64Value }
            }
        }
        if let cands = obj["char_cands"] as? [String: [NSNumber]] {
            candTable = [UInt8](repeating: 0, count: nPoly * nLabels)
            for (c, ids) in cands {
                guard let ch = c.first, let pid = poly2id[ch] else { continue }
                for rid in ids {
                    let r = rid.intValue
                    if r >= 0 && r < nLabels { candTable[pid * nLabels + r] = 1 }
                }
            }
        }
        if let prim = obj["poly_primary"] as? [String: String] {
            for (c, p) in prim { if let ch = c.first { polyPrimary[ch] = p } }
        }
    }

    private func loadTSV(_ url: URL, _ body: (String, String) -> Void) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            if line.hasPrefix("#") { continue }
            let parts = line.split(separator: "\t")
            guard parts.count >= 2 else { continue }
            body(String(parts[0]), String(parts[1]))
        }
    }

    private func loadChars(_ url: URL) {
        loadTSV(url) { ch, py in
            if let c = ch.first { self.polyPrimary[c] = py }
        }
    }

    private func loadHomophones(_ url: URL) {
        loadTSV(url) { py, ch in
            if let c = ch.first { self.homophones[py] = c }
        }
    }

    private func loadSurnames(_ url: URL) {
        loadTSV(url) { ch, py in
            if let c = ch.first { self.surnamePinyin[c] = py }
        }
    }

    private func loadPhrases(_ url: URL) {
        loadTSV(url) { word, marks in
            guard word.count > 1 else { return }
            var arr: [(Int, String)] = []
            for kv in marks.split(separator: ",") {
                let p = kv.split(separator: ":")
                guard p.count == 2, let idx = Int(p[0]), idx < word.count else { continue }
                arr.append((idx, String(p[1])))
            }
            guard !arr.isEmpty else { return }
            self.phrases[word] = arr
            if word.count > self.maxPhraseLength { self.maxPhraseLength = word.count }
        }
    }

    private func loadLexicon(_ url: URL) throws {
        let b64 = try String(contentsOf: url, encoding: .utf8)
        guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else {
            throw NSError(domain: "G2PModel", code: 2, userInfo: [NSLocalizedDescriptionKey: "lexicon base64 decode failed"])
        }
        let headerLen = try data.withUnsafeBytes { raw -> Int in
            guard raw.count >= 4 else { throw NSError(domain: "G2PModel", code: 2, userInfo: [NSLocalizedDescriptionKey: "lexicon too small"]) }
            return Int(raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian)
        }
        let hdrData = data.subdata(in: 4..<(4 + headerLen))
        guard let hdr = try JSONSerialization.jsonObject(with: hdrData) as? [String: Any] else {
            throw NSError(domain: "G2PModel", code: 3, userInfo: [NSLocalizedDescriptionKey: "bad lexicon header"])
        }
        lexMaxLen = (hdr["max_len"] as? NSNumber)?.intValue ?? 6
        readings = hdr["readings"] as? [String] ?? []
        let lengths = hdr["lengths"] as? [String: [String: NSNumber]] ?? [:]
        var offset = 4 + headerLen
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            func copyArray<T>(_ type: T.Type, count: Int) -> [T] {
                let bytes = count * MemoryLayout<T>.stride
                if count == 0 { return [] }
                let tmp = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 8)
                defer { tmp.deallocate() }
                tmp.copyMemory(from: base + offset, byteCount: bytes)
                let arr = [T](UnsafeBufferPointer(start: tmp.assumingMemoryBound(to: T.self), count: count))
                offset += bytes
                return arr
            }
            for l in 2...lexMaxLen {
                let info = lengths[String(l)] ?? [:]
                let n = info["n"]?.intValue ?? 0
                let rows = info["syl_rows"]?.intValue ?? 0
                hi[l] = copyArray(UInt64.self, count: n)
                if l >= 5 { lo[l] = copyArray(UInt32.self, count: n) }
                off[l] = copyArray(Int32.self, count: rows + 1)
                syl[l] = copyArray(UInt16.self, count: rows * l)
            }
        }
    }

    private func ensureOnnx() -> OpaquePointer? {
        if onnxTried { return onnx }
        onnxTried = true
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("Pronunciation/g2p.onnx.b64"),
              let b64 = try? String(contentsOf: url, encoding: .utf8),
              let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else {
            loadError = "g2p.onnx.b64 missing"
            return nil
        }
        var err = [CChar](repeating: 0, count: 256)
        let s: OpaquePointer? = data.withUnsafeBytes { raw in
            g2p_onnx_create(raw.baseAddress, raw.count, &err, err.count)
        }
        if let s {
            onnx = s
        } else {
            loadError = "ort create failed: \(String(cString: err))"
        }
        return onnx
    }

    func preload() {
        ensureLoaded()
        if loadError == nil { _ = ensureOnnx() }
    }

    // MARK: - G2P inference

    /// Predicts pinyin (tone-number labels) for every polyphonic character in `text` (first 128 chars).
    func predict(_ text: String) -> [(pos: Int, pinyin: String)]? {
        ensureLoaded()
        guard loadError == nil, let session = ensureOnnx() else { return nil }
        let chars = Array(text.prefix(128))
        guard !chars.isEmpty else { return [] }
        var positions: [Int] = []
        for (i, c) in chars.enumerated() where poly2id[c] != nil { positions.append(i) }
        let pCount = positions.count
        guard pCount > 0, pCount * 8 <= 8 * 128 else { return [] }

        var charIds = [Int64](repeating: unkId, count: chars.count)
        for (i, c) in chars.enumerated() { if let id = vocab[c] { charIds[i] = id } }
        var polyIds = [Int64](repeating: 0, count: pCount)
        var posArr = [Int64](repeating: 0, count: pCount)
        for (pi, pos) in positions.enumerated() {
            polyIds[pi] = Int64(poly2id[chars[pos]] ?? 0)
            posArr[pi] = Int64(pos)
        }

        let feats = extractFeatures(chars)
        var spans = [Int64](repeating: -1, count: 48 * 2)
        for (k, sp) in feats.ranked.prefix(48).enumerated() {
            spans[k * 2] = Int64(sp.0)
            spans[k * 2 + 1] = Int64(sp.1)
        }
        var charLat = [Float](repeating: 0, count: chars.count * 4)
        for i in 0..<(chars.count * 4) { charLat[i] = feats.charLat[i] }
        var lexItems = [Int64](repeating: -1, count: pCount * 8 * 4)
        var lexTiling = [Float](repeating: 0, count: pCount * 8 * 3)
        for (pi, pos) in positions.enumerated() {
            let items = matchPositionRich(chars, pos: pos, startsAt: feats.startsAt, endsAt: feats.endsAt, allSpans: feats.allSpans, byPos: feats.byPos)
            for (m, it) in items.prefix(8).enumerated() {
                let base = (pi * 8 + m) * 4
                lexItems[base] = Int64(it.s)
                lexItems[base + 1] = Int64(it.e)
                lexItems[base + 2] = Int64(it.rid)
                lexItems[base + 3] = Int64(it.l)
                let tbase = (pi * 8 + m) * 3
                lexTiling[tbase] = Float(it.left)
                lexTiling[tbase + 1] = Float(it.right)
                lexTiling[tbase + 2] = Float(it.conflict)
            }
        }

        let outCount = pCount * nLabels
        let outPtr = UnsafeMutablePointer<Float>.allocate(capacity: max(outCount, 1))
        defer { outPtr.deallocate() }
        outPtr.initialize(repeating: 0, count: max(outCount, 1))
        let cPtr = UnsafeMutablePointer<Int64>.allocate(capacity: max(charIds.count, 1))
        let pPtr = UnsafeMutablePointer<Int64>.allocate(capacity: max(pCount, 1))
        let posPtr = UnsafeMutablePointer<Int64>.allocate(capacity: max(pCount, 1))
        let latPtr = UnsafeMutablePointer<Float>.allocate(capacity: max(charLat.count, 1))
        let spPtr = UnsafeMutablePointer<Int64>.allocate(capacity: 96)
        let liPtr = UnsafeMutablePointer<Int64>.allocate(capacity: max(lexItems.count, 1))
        let ltPtr = UnsafeMutablePointer<Float>.allocate(capacity: max(lexTiling.count, 1))
        defer {
            cPtr.deallocate(); pPtr.deallocate(); posPtr.deallocate(); latPtr.deallocate()
            spPtr.deallocate(); liPtr.deallocate(); ltPtr.deallocate()
        }
        cPtr.initialize(from: charIds, count: charIds.count)
        pPtr.initialize(from: polyIds, count: polyIds.count)
        posPtr.initialize(from: posArr, count: posArr.count)
        latPtr.initialize(from: charLat, count: charLat.count)
        spPtr.initialize(from: spans, count: spans.count)
        liPtr.initialize(from: lexItems, count: lexItems.count)
        ltPtr.initialize(from: lexTiling, count: lexTiling.count)
        var err = [CChar](repeating: 0, count: 256)
        let rc = g2p_onnx_run(session, cPtr, Int64(charIds.count), pPtr, posPtr, Int64(pCount),
                              latPtr, spPtr, Int64(48), liPtr, ltPtr, Int64(nLabels), outPtr, &err, err.count)
        guard rc == 0 else {
            loadError = "ort run failed: \(String(cString: err))"
            return nil
        }
        let outLogp = Array(UnsafeBufferPointer(start: outPtr, count: outCount))
        var result: [(Int, String)] = []
        result.reserveCapacity(pCount)
        for pi in 0..<pCount {
            let base = pi * nLabels
            var best = 0
            var bestV = outLogp[base]
            if nLabels > 1 {
                for k in 1..<nLabels where outLogp[base + k] > bestV {
                    bestV = outLogp[base + k]
                    best = k
                }
            }
            if best < labels.count {
                result.append((positions[pi], labels[best]))
            }
        }
        return result
    }

    // MARK: - lexicon lattice (port of g2pS compact_lexicon.py)

    private struct Features {
        let ranked: [(Int, Int)]
        let charLat: [Float]
        let startsAt: [Int]
        let endsAt: [Int]
        let allSpans: [(Int, Int)]
        let byPos: [[Hit]]
    }

    private func encodeU16(_ chars: [Character]) -> [UInt16] {
        var out: [UInt16] = []
        out.reserveCapacity(chars.count)
        for c in chars {
            let v = c.unicodeScalars.first?.value ?? 0
            out.append(v <= 0xFFFF ? UInt16(v) : 0)
        }
        return out
    }

    private func matchHits(_ u: [UInt16]) -> [Hit] {
        var hits: [Hit] = []
        let n = u.count
        if n < 2 { return hits }
        for l in 2...min(lexMaxLen, n) {
            guard let hiArr = hi[l], !hiArr.isEmpty else { continue }
            let count = hiArr.count
            var s = 0
            while s <= n - l {
                var qhi: UInt64
                if l == 2 {
                    qhi = (UInt64(u[s]) << 16) | UInt64(u[s + 1])
                } else if l == 3 {
                    qhi = (UInt64(u[s]) << 32) | (UInt64(u[s + 1]) << 16) | UInt64(u[s + 2])
                } else {
                    qhi = (UInt64(u[s]) << 48) | (UInt64(u[s + 1]) << 32) | (UInt64(u[s + 2]) << 16) | UInt64(u[s + 3])
                }
                var low = 0
                var high = count
                while low < high {
                    let mid = (low + high) / 2
                    if hiArr[mid] < qhi { low = mid + 1 } else { high = mid }
                }
                var j = low
                if j < count, hiArr[j] == qhi {
                    if l <= 4 {
                        hits.append(Hit(s: s, e: s + l - 1, l: l, idx: j))
                    } else if let loArr = lo[l] {
                        let targetLo: UInt32 = l == 5 ? UInt32(u[s + 4]) : ((UInt32(u[s + 4]) << 16) | UInt32(u[s + 5]))
                        while j < count, hiArr[j] == qhi {
                            if loArr[j] == targetLo {
                                hits.append(Hit(s: s, e: s + l - 1, l: l, idx: j))
                                break
                            }
                            j += 1
                        }
                    }
                }
                s += 1
            }
        }
        hits.sort { a, b in
            if a.s != b.s { return a.s < b.s }
            return a.e < b.e
        }
        return hits
    }

    private func extractFeatures(_ chars: [Character]) -> Features {
        let n = chars.count
        let u = encodeU16(chars)
        let hits = matchHits(u)
        let allSpans = hits.map { ($0.s, $0.e) }
        var startsAt = [Int](repeating: 0, count: n)
        var endsAt = [Int](repeating: 0, count: n)
        var midsAt = [Int](repeating: 0, count: n)
        var maxCov = [Int](repeating: 0, count: n)
        var byPos = [[Hit]](repeating: [], count: n)
        for h in hits {
            startsAt[h.s] += 1
            endsAt[h.e] += 1
            for k in h.s...h.e {
                byPos[k].append(h)
                if h.l > maxCov[k] { maxCov[k] = h.l }
                if h.s < k && k < h.e { midsAt[k] += 1 }
            }
        }
        var charLat = [Float](repeating: 0, count: n * 4)
        let inv = Float(1.0) / Float(lexMaxLen)
        for i in 0..<n {
            charLat[i * 4] = startsAt[i] > 0 ? 1 : 0
            charLat[i * 4 + 1] = endsAt[i] > 0 ? 1 : 0
            charLat[i * 4 + 2] = midsAt[i] > 0 ? 1 : 0
            charLat[i * 4 + 3] = Float(min(maxCov[i], lexMaxLen)) * inv
        }
        var ranked: [(Int, Int)]
        if allSpans.count > 48 {
            ranked = allSpans.sorted { a, b in
                let la = a.1 - a.0
                let lb = b.1 - b.0
                if la != lb { return la > lb }
                return a.0 < b.0
            }
        } else {
            ranked = allSpans
        }
        if ranked.count > 48 { ranked = Array(ranked.prefix(48)) }
        return Features(ranked: ranked, charLat: charLat, startsAt: startsAt, endsAt: endsAt, allSpans: allSpans, byPos: byPos)
    }

    private static func isCJK(_ ch: Character) -> Bool {
        guard let v = ch.unicodeScalars.first?.value else { return false }
        return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
    }

    private func matchPositionRich(_ chars: [Character], pos: Int, startsAt: [Int], endsAt: [Int], allSpans: [(Int, Int)], byPos: [[Hit]]) -> [LexItem] {
        let n = chars.count
        guard pos >= 0, pos < byPos.count else { return [] }
        let posHits = byPos[pos]
        if posHits.isEmpty { return [] }
        var items: [LexItem] = []
        var seen = Set<String>()
        let loP = pos - lexMaxLen
        let hiP = pos + lexMaxLen
        let localSpans = allSpans.filter { $0.1 >= loP && $0.0 <= hiP }
        for h in posHits {
            let leftTiled: Double = (h.s == 0 || !Self.isCJK(chars[h.s - 1]) || endsAt[h.s - 1] > 0) ? 1.0 : 0.0
            let rightTiled: Double = (h.e == n - 1 || !Self.isCJK(chars[h.e + 1]) || startsAt[h.e + 1] > 0) ? 1.0 : 0.0
            var conflicts = 0
            for sp in localSpans {
                let a = sp.0, b = sp.1
                if (a < h.s && h.s <= b && b < h.e) || (h.s < a && a <= h.e && h.e < b) { conflicts += 1 }
            }
            let conflictScore = Double(min(conflicts, 4)) * 0.25
            guard let offArr = off[h.l], h.idx + 1 < offArr.count, let sylArr = syl[h.l] else { continue }
            let o0 = Int(offArr[h.idx])
            let o1 = Int(offArr[h.idx + 1])
            let rel = pos - h.s
            guard rel >= 0, rel < h.l else { continue }
            for row in o0..<o1 {
                let sidx = Int(sylArr[row * h.l + rel])
                guard sidx < readings.count, let rid = label2id[readings[sidx]] else { continue }
                let key = "\(h.s):\(rid)"
                if seen.contains(key) { continue }
                seen.insert(key)
                items.append(LexItem(s: h.s, e: h.e, rid: rid, l: h.l, left: leftTiled, right: rightTiled, conflict: conflictScore))
            }
        }
        if items.count > 1 {
            items.sort { a, b in
                let ta = a.left + a.right
                let tb = b.left + b.right
                if ta != tb { return ta > tb }
                if a.l != b.l { return a.l > b.l }
                if a.s != b.s { return a.s < b.s }
                return String(a.rid) < String(b.rid)
            }
        }
        if items.count > 8 { items = Array(items.prefix(8)) }
        return items
    }

    // MARK: - phrase lexicon lookup

    func matchPhrase(_ chars: [Character], at i: Int) -> (Int, [(Int, String)])? {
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
}
