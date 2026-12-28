import Foundation

enum VoiceprintStore {
    static let service = "com.deven.personalassistant.voiceprint"
    static let account = "owner"
    static let dimension = 192

    static func save(_ embedding: [Float]) -> Bool {
        guard embedding.count == dimension else { return false }
        let data = embedding.withUnsafeBufferPointer { Data(buffer: $0) }
        return KeychainStore.save(data, service: service, account: account)
    }

    static func load() -> [Float]? {
        guard let data = KeychainStore.load(service: service, account: account),
              data.count == dimension * MemoryLayout<Float>.size else { return nil }
        return data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
    }

    static func delete() {
        KeychainStore.delete(service: service, account: account)
    }

    static var hasVoiceprint: Bool {
        load() != nil
    }
}
