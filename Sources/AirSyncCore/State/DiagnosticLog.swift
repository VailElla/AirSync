import Darwin
import Foundation
import OSLog

/// Menu and file share the same timestamp and event text. Disk I/O runs off the
/// main and audio threads. O_APPEND also preserves entries from a second instance.
@MainActor
public final class DiagnosticLog {
    private let directory: URL
    private let writes = DispatchQueue(label: "com.airsync.diagnostic-log", qos: .utility)
    private let formatter = DateFormatter()

    public init(directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/AirSync", isDirectory: true)) {
        self.directory = directory
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS xxx"
    }

    @discardableResult
    public func append(_ message: String, at date: Date = Date(), timeZone: TimeZone = .current) -> String {
        if formatter.timeZone != timeZone { formatter.timeZone = timeZone }
        let timestamp = formatter.string(from: date)
        let text = message.components(separatedBy: .newlines).joined(separator: " ")
        let line = "[\(timestamp)] \(text)"
        let file = directory.appendingPathComponent("AirSync-\(timestamp.prefix(10)).log")
        writes.async { [directory] in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let fd = open(file.path, O_CREAT | O_APPEND | O_WRONLY | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                try handle.write(contentsOf: Data((line + "\n").utf8))
                try handle.close()
            } catch {
                Logger(subsystem: "com.airsync.native.menubar", category: "diagnostics")
                    .error("Could not append local diagnostic log: \(error.localizedDescription, privacy: .public)")
            }
        }
        return line
    }

    public func flush() { writes.sync {} }
}
