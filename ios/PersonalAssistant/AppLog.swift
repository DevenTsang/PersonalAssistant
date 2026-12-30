import Foundation
import Combine
import os

final class AppLog: ObservableObject {
    @Published private(set) var lines: [String] = []

    let currentLogURL: URL
    private let logsDirectory: URL
    private let ioQueue = DispatchQueue(label: "com.deven.personalassistant.log.io")
    private let stateLock = NSLock()
    private let logger = Logger(subsystem: "com.deven.personalassistant", category: "app")
    private let maxMemoryLines = 800
    private let maxFiles = 10

    init() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        logsDirectory = docs.appendingPathComponent("Logs", isDirectory: true)
        try? fm.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        currentLogURL = logsDirectory.appendingPathComponent("app-\(fmt.string(from: Date())).log")
        if !fm.fileExists(atPath: currentLogURL.path) {
            fm.createFile(atPath: currentLogURL.path, contents: Data())
        }
        pruneOldFiles()
    }

    func log(_ message: String) {
        let ts = Date().formatted(date: .omitted, time: .standard)
        let line = "[\(ts)] \(message)"
        logger.log("\(line, privacy: .public)")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lines.append(line)
            if self.lines.count > self.maxMemoryLines {
                self.lines.removeFirst(self.lines.count - self.maxMemoryLines)
            }
        }
        ioQueue.async { [currentLogURL] in
            guard let data = (line + "\n").data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: currentLogURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        }
    }

    var latestLogURL: URL {
        currentLogURL
    }

    var allLogFiles: [URL] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: logsDirectory, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix("app-") && $0.pathExtension == "log" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func pruneOldFiles() {
        let files = allLogFiles
        guard files.count > maxFiles else { return }
        for url in files.dropFirst(maxFiles) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
