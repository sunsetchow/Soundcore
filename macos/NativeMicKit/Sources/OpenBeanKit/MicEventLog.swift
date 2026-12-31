// SPDX-License-Identifier: Apache-2.0
// Adapted from BeanMic's Logger.swift. Only log app-generated status messages.
import Foundation

public final class MicEventLog: @unchecked Sendable {
    public let url: URL
    private let queue = DispatchQueue(label: "soundcore.lightMic.log", qos: .utility)
    private let limit: UInt64
    private let format: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    public init(directory: URL, limit: UInt64 = 1_048_576) {
        url = directory.appendingPathComponent("LightweightMic.log")
        self.limit = limit
    }

    public func write(_ message: String) {
        let date = Date()
        queue.async { [self] in
            do {
                let files = FileManager.default
                let data = Data("[\(format.string(from: date))] \(message)\n".utf8)
                if files.fileExists(atPath: url.path) {
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    if try handle.seekToEnd() + UInt64(data.count) <= limit {
                        try handle.write(contentsOf: data)
                        return
                    }
                    let backup = url.deletingLastPathComponent().appendingPathComponent("LightweightMic.previous.log")
                    if files.fileExists(atPath: backup.path) { try files.removeItem(at: backup) }
                    try files.moveItem(at: url, to: backup)
                }
                try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                NSLog("轻量麦克风日志写入失败，错误码 %ld", (error as NSError).code)
            }
        }
    }

    public func flush() { queue.sync {} }
}
