import Foundation

/// Keychain-persisted owner voiceprint slots: 手机麦1 / 手机麦2 / 耳机麦, one 192-d CAM++ embedding each.
/// A slot is replaced only by a successful re-recording (saveTemplate). Legacy "owner" data (up to 3 phone chunks) migrates to 手机麦1/手机麦2.
enum VoiceprintStore {
    enum Slot: String, CaseIterable {
        case phone1, phone2, headset

        var title: String {
            switch self {
            case .phone1: return "手机麦1"
            case .phone2: return "手机麦2"
            case .headset: return "耳机麦"
            }
        }
    }

    static let service = "com.deven.personalassistant.voiceprint"
    static let legacyAccount = "owner"
    static let dimension = 192
    static let maxTemplates = Slot.allCases.count

    private static func account(for slot: Slot) -> String {
        switch slot {
        case .phone1: return "owner_phone1"
        case .phone2: return "owner_phone2"
        case .headset: return "owner_headset"
        }
    }

    private static func encode(_ embedding: [Float]) -> Data {
        embedding.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func decodeSingle(_ data: Data?) -> [Float]? {
        guard let data else { return nil }
        let stride = dimension * MemoryLayout<Float>.size
        guard data.count == stride else { return nil }
        return data.withUnsafeBytes { raw in Array(raw.bindMemory(to: Float.self)) }
    }

    private static func decodeMany(_ data: Data?, limit: Int) -> [[Float]] {
        guard let data else { return [] }
        let stride = dimension * MemoryLayout<Float>.size
        guard data.count >= stride, data.count % stride == 0 else { return [] }
        let flat: [Float] = data.withUnsafeBytes { raw in Array(raw.bindMemory(to: Float.self)) }
        let n = min(flat.count / dimension, limit)
        return (0..<n).map { Array(flat[($0 * dimension)..<(($0 + 1) * dimension)]) }
    }

    private static func migrateLegacyIfNeeded() {
        guard let data = KeychainStore.load(service: service, account: legacyAccount) else { return }
        let legacy = decodeMany(data, limit: 2)
        if let first = legacy.first, KeychainStore.load(service: service, account: account(for: .phone1)) == nil {
            _ = KeychainStore.save(encode(first), service: service, account: account(for: .phone1))
        }
        if legacy.count > 1, KeychainStore.load(service: service, account: account(for: .phone2)) == nil {
            _ = KeychainStore.save(encode(legacy[1]), service: service, account: account(for: .phone2))
        }
        KeychainStore.delete(service: service, account: legacyAccount)
    }

    static func loadTemplate(slot: Slot) -> [Float]? {
        migrateLegacyIfNeeded()
        return decodeSingle(KeychainStore.load(service: service, account: account(for: slot)))
    }

    static func saveTemplate(_ embedding: [Float], slot: Slot) -> Bool {
        migrateLegacyIfNeeded()
        guard embedding.count == dimension else { return false }
        return KeychainStore.save(encode(embedding), service: service, account: account(for: slot))
    }

    static func loadTemplates() -> [[Float]]? {
        migrateLegacyIfNeeded()
        let all = Slot.allCases.compactMap { decodeSingle(KeychainStore.load(service: service, account: account(for: $0))) }
        return all.isEmpty ? nil : all
    }

    static func filledSlots() -> [Slot] {
        migrateLegacyIfNeeded()
        return Slot.allCases.filter { decodeSingle(KeychainStore.load(service: service, account: account(for: $0))) != nil }
    }

    @discardableResult
    static func updateTemplate(at index: Int, embedding: [Float]) -> Bool {
        migrateLegacyIfNeeded()
        guard embedding.count == dimension else { return false }
        let slots = Slot.allCases.filter { decodeSingle(KeychainStore.load(service: service, account: account(for: $0))) != nil }
        guard index >= 0, index < slots.count else { return false }
        return KeychainStore.save(encode(embedding), service: service, account: account(for: slots[index]))
    }

    static func delete() {
        KeychainStore.delete(service: service, account: legacyAccount)
        for slot in Slot.allCases {
            KeychainStore.delete(service: service, account: account(for: slot))
        }
    }

    static var hasVoiceprint: Bool {
        loadTemplates() != nil
    }

    static func normalized(_ v: [Float]) -> [Float] {
        var sq: Float = 0
        for x in v { sq += x * x }
        let norm = sqrt(sq)
        guard norm > 0 else { return v }
        return v.map { $0 / norm }
    }
}
