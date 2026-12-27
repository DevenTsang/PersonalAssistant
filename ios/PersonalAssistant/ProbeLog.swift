import Foundation
import SwiftUI

final class ProbeLog: ObservableObject {
    @Published private(set) var lines: [String] = []

    func log(_ message: String) {
        let ts = Date().formatted(date: .omitted, time: .standard)
        let line = "[\(ts)] \(message)"
        DispatchQueue.main.async {
            self.lines.append(line)
            if self.lines.count > 500 {
                self.lines.removeFirst(self.lines.count - 500)
            }
        }
    }

    func clear() {
        DispatchQueue.main.async {
            self.lines.removeAll()
        }
    }

    var fullText: String {
        lines.joined(separator: "\n")
    }
}

struct LogView: View {
    @ObservedObject var log: ProbeLog

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("日志 (\(log.lines.count))").font(.headline)
                Spacer()
                Button("清空") { log.clear() }
            }
            ScrollView {
                ScrollViewReader { proxy in
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(log.lines.enumerated()), id: \.offset) { idx, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                                .id(idx)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onChange(of: log.lines.count) { _, newValue in
                        if newValue > 0 {
                            proxy.scrollTo(newValue - 1, anchor: .bottom)
                        }
                    }
                }
            }
            .frame(minHeight: 260)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(8)
        }
    }
}
