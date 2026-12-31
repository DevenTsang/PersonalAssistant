import Foundation

/// Keychain-persisted owner voiceprint templates (1…3 × 192-d CAM++ embeddings).
/// Legacy single-template data (192 floats) is still readable as one template.
enum VoiceprintStore {
    static let service = "com.deven.personalassistant.voiceprint"
    static let account = "owner"
    static let dimension = 192
    static let maxTemplates = 3

    static func saveTemplates(_ templates: [[Float]]) -> Bool {
        let valid = templates.filter { $0.count == dimension }
        guard !valid.isEmpty, valid.count <= maxTemplates else { return false }
        let flat = valid.flatMap { $0 }
        let data = flat.withUnsafeBufferPointer { Data(buffer: $0) }
        return KeychainStore.save(data, service: service, account: account)
    }

    static func loadTemplates() -> [[Float]]? {
        guard let data = KeychainStore.load(service: service, account: account) else { return nil }
        let stride = dimension * MemoryLayout<Float>.size
        guard data.count >= stride, data.count % stride == 0 else { return nil }
        let flat: [Float] = data.withUnsafeBytes { raw in Array(raw.bindMemory(to: Float.self)) }
        let n = flat.count / dimension
        guard n >= 1, n <= maxTemplates else { return nil }
        return (0..<n).map { Array(flat[($0 * dimension)..<(($0 + 1) * dimension)]) }
    }

    // M1.7.11: prefer saveTemplates/loadTemplates; single-template helpers kept for compatibility.
    static func save(_ embedding: [Float]) -> Bool {
        saveTemplates([embedding])
    }

    static func load() -> [Float]? {
        loadTemplates()?.first
    }

    static func delete() {
        KeychainStore.delete(service: service, account: account)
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
