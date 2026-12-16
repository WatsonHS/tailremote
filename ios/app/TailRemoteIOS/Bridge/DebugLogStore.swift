import Foundation

/// Persistent rolling debug log stored inside the app sandbox (`Library/Caches/tailremote-debug.log`)
/// so offline / 5G Cellular sessions (where LAN `devicectl --console` detaches) can be pulled verbatim
/// via `xcrun devicectl device copy from --domain-type appDataContainer`.
final class DebugLogStore: @unchecked Sendable {
    static let shared = DebugLogStore()

    private let queue = DispatchQueue(label: "com.tailremote.ios.debug-log-store", qos: .utility)
    private let maxBytes: UInt64 = 512 * 1024
    private let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    let fileURL: URL
    private let backupURL: URL

    init(directory: URL? = nil) {
        let baseDir = directory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.fileURL = baseDir.appendingPathComponent("tailremote-debug.log")
        self.backupURL = baseDir.appendingPathComponent("tailremote-debug.prev.log")
    }

    func write(_ line: String) {
        let stamp = formatter.string(from: Date())
        let formatted = "\(stamp) \(line)\n"
        queue.async { [weak self] in
            self?.appendLocked(formatted)
        }
    }

    func flushSync() {
        queue.sync {}
    }

    private func appendLocked(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? UInt64,
           size >= maxBytes {
            try? fm.removeItem(at: backupURL)
            try? fm.moveItem(at: fileURL, to: backupURL)
        }
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: data)
            return
        }
        guard let fh = try? FileHandle(forWritingTo: fileURL) else { return }
        defer { try? fh.close() }
        do {
            try fh.seekToEnd()
            try fh.write(contentsOf: data)
        } catch {
            // Best-effort diagnostic logging; never crash app on I/O errors.
        }
    }
}
