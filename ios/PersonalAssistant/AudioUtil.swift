import Foundation
import AVFoundation

enum AudioUtil {
    static var isMicGranted: Bool {
        AVAudioApplication.shared.recordPermission == .granted
    }

    static var isMicDenied: Bool {
        AVAudioApplication.shared.recordPermission == .denied
    }

    static func requestMicPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    static func convert(_ buffer: AVAudioPCMBuffer, using converter: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 4
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var error: NSError?
        var supplied = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        converter.convert(to: out, error: &error, withInputFrom: inputBlock)
        return error == nil ? out : nil
    }

    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        var sumA: Float = 0
        var sumB: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            sumA += a[i] * a[i]
            sumB += b[i] * b[i]
        }
        let magA = sqrt(sumA)
        let magB = sqrt(sumB)
        guard magA > 0 && magB > 0 else { return 0 }
        return dot / (magA * magB)
    }
}
