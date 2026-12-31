// SPDX-License-Identifier: Apache-2.0
// Local adaptation of BeanMic's file-list fallback for missing start events.
import Foundation

/// A start acknowledgement does not guarantee a new-file notification.
/// Reuse the current session, even when the file list lags behind the recorder.
@MainActor
public enum MicStartRecovery {
    public static func resolve(
        excluding previous: Set<UInt32>,
        pending: () -> Bool,
        isRecording: () async throws -> Bool?,
        newest: () async throws -> UInt32?,
        wait: () async throws -> Void = { try await Task.sleep(nanoseconds: 350_000_000) }
    ) async throws -> UInt32? {
        for attempt in 0..<3 {
            guard pending() else { return nil }
            if attempt > 0 { try await wait() }
            guard pending() else { return nil }
            // An event can open the stream, stop the take or replace the
            // connection while any of these requests is suspended.
            let active = try await isRecording()
            guard pending() else { return nil }
            guard active == true else { continue }
            let id = try await newest()
            guard pending() else { return nil }
            if let id, id != 0, !previous.contains(id) { return id }
        }
        return nil
    }
}
