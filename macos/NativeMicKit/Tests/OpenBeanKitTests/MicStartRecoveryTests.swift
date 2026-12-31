import XCTest
import OpenBeanKit

final class MicStartRecoveryTests: XCTestCase {
    @MainActor func testMissingNotificationCanAttachToNewTake() async throws {
        let result = try await MicStartRecovery.resolve(
            excluding: [10], pending: { true }, isRecording: { true }, newest: { 11 }, wait: {})
        XCTAssertEqual(result, 11)
    }

    @MainActor func testDelayedListSkipsStaleAndEmptyResults() async throws {
        var responses: [UInt32?] = [10, nil, 11]
        let result = try await MicStartRecovery.resolve(
            excluding: [10], pending: { true }, isRecording: { true },
            newest: { responses.removeFirst() }, wait: {})
        XCTAssertEqual(result, 11)
        XCTAssertTrue(responses.isEmpty)
    }

    @MainActor func testOldFileAloneCannotStartStream() async throws {
        var requests = 0
        let result = try await MicStartRecovery.resolve(
            excluding: [10], pending: { true }, isRecording: { true },
            newest: { requests += 1; return 10 }, wait: {})
        XCTAssertNil(result)
        XCTAssertEqual(requests, 3)
    }

    @MainActor func testInactiveRecorderDoesNotOpenFile() async throws {
        let result = try await MicStartRecovery.resolve(
            excluding: [], pending: { true }, isRecording: { false },
            newest: { XCTFail("Unexpected file lookup"); return 11 }, wait: {})
        XCTAssertNil(result)
    }

    @MainActor func testLateNotificationTakesPrecedenceOverList() async throws {
        var pending = true
        let result = try await MicStartRecovery.resolve(
            excluding: [], pending: { pending }, isRecording: { true },
            newest: { pending = false; return 11 }, wait: {})
        XCTAssertNil(result)
    }

    @MainActor func testStoppedDuringStatusQueryDoesNotOpenFile() async throws {
        var pending = true
        let result = try await MicStartRecovery.resolve(
            excluding: [], pending: { pending }, isRecording: { pending = false; return true },
            newest: { XCTFail("Unexpected file lookup"); return 11 }, wait: {})
        XCTAssertNil(result)
    }

    @MainActor func testAlreadyActiveTakeMayReuseIDButNeverZero() async throws {
        var responses: [UInt32] = [0, 10]
        let result = try await MicStartRecovery.resolve(
            excluding: [], pending: { true }, isRecording: { true },
            newest: { responses.removeFirst() }, wait: {})
        XCTAssertEqual(result, 10)
    }
}

final class MicEventLogTests: XCTestCase {
    func testLogsFlushInOrderAndRotate() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = MicEventLog(directory: directory, limit: 100)
        log.write("收音启动")
        log.write("收音停止")
        log.flush()
        let text = try String(contentsOf: log.url, encoding: .utf8)
        XCTAssertEqual(text.split(separator: "\n").map { String($0.suffix(4)) }, ["收音启动", "收音停止"])
        log.write("查询设备录音")
        log.flush()
        let backup = directory.appendingPathComponent("LightweightMic.previous.log")
        XCTAssertEqual(try String(contentsOf: backup, encoding: .utf8), text)
        XCTAssertTrue(try String(contentsOf: log.url, encoding: .utf8).contains("查询设备录音"))
        for _ in 0..<12 { log.write("再次收音") }
        log.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
        for file in [log.url, backup] { XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 100) }
    }
}
