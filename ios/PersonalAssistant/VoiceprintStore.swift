import Foundation

/// Keychain-persisted owner voiceprint templates: phone-mic slots (≤2) in "owner" and one headset-mic slot in "owner_headset".
/// Legacy data stored up to 3 phone chunks in "owner"; reads are capped to the 2 phone slots.
enum VoiceprintStore {
    static let service = "com.deven.personalassistant.voiceprint"
    static let account = "owner"
    static let headsetAccount = "owner_headset"
    static let dimension = 192
    static let maxPhoneTemplates = 2
    static let maxHeadsetTemplates = 1
    static let maxTemplates = 3

    private static func encode(_ templates: [[Float]]) -> Data {
        let flat = templates.flatMap { $0 }
        return flat.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func decode(_ data: Data?, limit: Int) -> [[Float]]? {
        guard let data else { return nil }
        let stride = dimension * MemoryLayout<Float>.size
        guard data.count >= stride, data.count % stride == 0 else { return nil }
        let flat: [Float] = data.withUnsafeBytes { raw in Array(raw.bindMemory(to: Float.self)) }
        let n = min(flat.count / dimension, limit)
        guard n >= 1 else { return nil }
        return (0..<n).map { Array(flat[($0 * dimension)..<(($0 + 1) * dimension)]) }
    }

    private static func save(_ templates: [[Float]], account: String, limit: Int) -> Bool {
        let valid = templates.filter { $0.count == dimension }
        guard !valid.isEmpty, valid.count <= limit else { return false }
        return KeychainStore.save(encode(valid), service: service, account: account)
    }

    static func savePhoneTemplates(_ templates: [[Float]]) -> Bool {
        save(templates, account: account, limit: maxPhoneTemplates)
    }

    static func loadPhoneTemplates() -> [[Float]]? {
        decode(KeychainStore.load(service: service, account: account), limit: maxPhoneTemplates)
    }

    static func saveHeadsetTemplate(_ embedding: [Float]) -> Bool {
        save([embedding], account: headsetAccount, limit: maxHeadsetTemplates)
    }

    static func loadHeadsetTemplates() -> [[Float]]? {
        decode(KeychainStore.load(service: service, account: headsetAccount), limit: maxHeadsetTemplates)
    }

    /// Combined templates for matching/adaptation: phone slots first, then the headset slot.
    static func loadTemplates() -> [[Float]]? {
        var all = loadPhoneTemplates() ?? []
        if let headset = loadHeadsetTemplates() { all.append(contentsOf: headset) }
        return all.isEmpty ? nil : all
    }

    static func addTemplate(_ embedding: [Float], isHeadsetInput: Bool) -> [[Float]]? {
        guard embedding.count == dimension else { return nil }
        if isHeadsetInput {
            guard loadHeadsetTemplates() == nil, saveHeadsetTemplate(embedding) else { return nil }
        } else {
            var phone = loadPhoneTemplates() ?? []
            guard phone.count < maxPhoneTemplates else { return nil }
            phone.append(embedding)
            guard savePhoneTemplates(phone) else { return nil }
        }
        return loadTemplates()
    }

    @discardableResult
    static func updateTemplate(at index: Int, embedding: [Float]) -> Bool {
        guard embedding.count == dimension else { return false }
        var phone = loadPhoneTemplates() ?? []
        if index < phone.count {
            phone[index] = embedding
            return savePhoneTemplates(phone)
        }
        let hi = index - phone.count
        let headset = loadHeadsetTemplates() ?? []
        guard hi >= 0, hi < headset.count else { return false }
        return saveHeadsetTemplate(embedding)
    }

    // Legacy helpers kept for compatibility.
    static func saveTemplates(_ templates: [[Float]]) -> Bool {
        savePhoneTemplates(Array(templates.prefix(maxPhoneTemplates)))
    }

    static func save(_ embedding: [Float]) -> Bool {
        savePhoneTemplates([embedding])
    }

    static func load() -> [Float]? {
        loadTemplates()?.first
    }

    static func deleteHeadsetTemplate() {
        KeychainStore.delete(service: service, account: headsetAccount)
    }

    static func delete() {
        KeychainStore.delete(service: service, account: account)
        KeychainStore.delete(service: service, account: headsetAccount)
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
