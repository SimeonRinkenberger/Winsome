import Foundation

/// Logs to both the unified log (NSLog) and ~/Library/Logs/RedQuits.log so
/// behavior can be inspected after the fact.
enum RQLog {
    private static let queue = DispatchQueue(label: "redquits.log")

    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/RedQuits.log")

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    static func setUp() {
        queue.async {
            let manager = FileManager.default
            try? manager.createDirectory(at: fileURL.deletingLastPathComponent(),
                                         withIntermediateDirectories: true)
            let size = (try? manager.attributesOfItem(atPath: fileURL.path)[.size]) as? Int ?? 0
            if size > 2_000_000 {
                try? manager.removeItem(at: fileURL)
            }
        }
    }

    static func log(_ message: String) {
        NSLog("%@", "RedQuits: " + message)
        queue.async {
            guard let data = (stamp.string(from: Date()) + "  " + message + "\n").data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: fileURL)
            }
        }
    }
}

func rqLog(_ message: String) {
    RQLog.log(message)
}
