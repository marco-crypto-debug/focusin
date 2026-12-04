import Foundation

/// 除錯診斷日誌：非阻塞串行佇列寫入 `~/Library/Logs/FocusIn-diag.log`，
/// 避免即時影音與網路執行緒因同步檔案 I/O 卡頓。
enum DiagLog {
    private static let queue = DispatchQueue(label: "focusin.diaglog.io", qos: .utility)
    private static let logPath = NSString(string: "~/Library/Logs/FocusIn-diag.log").expandingTildeInPath
    private static let rotatedLogPath = NSString(string: "~/Library/Logs/FocusIn-diag.log.1").expandingTildeInPath
    private static let maxLogBytes: UInt64 = 5 * 1024 * 1024
    private static let processName = ProcessInfo.processInfo.processName
    private static var cachedHandle: FileHandle?
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func log(_ text: String) {
        let now = Date()
        queue.async {
            let timestamp = formatter.string(from: now)
            let line = "[\(processName)] [\(timestamp)] \(text)\n"
            guard let data = line.data(using: .utf8) else { return }
            let fm = FileManager.default
            if let fh = cachedHandle {
                do {
                    let endOffset = try fh.seekToEnd()
                    if endOffset >= maxLogBytes {
                        try? fh.close()
                        cachedHandle = nil
                        try? fm.removeItem(atPath: rotatedLogPath)
                        try? fm.moveItem(atPath: logPath, toPath: rotatedLogPath)
                    } else {
                        try fh.write(contentsOf: data)
                        return
                    }
                } catch {
                    try? fh.close()
                    cachedHandle = nil
                }
            }
            if !fm.fileExists(atPath: logPath) {
                fm.createFile(atPath: logPath, contents: data)
                cachedHandle = FileHandle(forWritingAtPath: logPath)
            } else if let fh = FileHandle(forWritingAtPath: logPath) {
                if let endOffset = try? fh.seekToEnd(), endOffset >= maxLogBytes {
                    try? fh.close()
                    try? fm.removeItem(atPath: rotatedLogPath)
                    try? fm.moveItem(atPath: logPath, toPath: rotatedLogPath)
                    fm.createFile(atPath: logPath, contents: data)
                    cachedHandle = FileHandle(forWritingAtPath: logPath)
                } else {
                    cachedHandle = fh
                    try? fh.write(contentsOf: data)
                }
            }
        }
    }
}
