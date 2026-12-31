import XCTest
import OpenBeanKit

final class BoundRecorderTests: XCTestCase {
    let uuid = UUID()
    let address = "02:03:04:05:06:07"

    func testExactIdentifierDoesNotRequireAdvertisementData() {
        let recorder = BoundRecorder(id: uuid, address: address)
        XCTAssertTrue(recorder.matches(id: uuid, address: nil, serviceMatch: false))
        XCTAssertFalse(recorder.matches(id: uuid, address: "AA:BB:CC:DD:EE:FF", serviceMatch: true))
    }

    func testNewIdentifierRequiresMatchingAddressAndService() {
        let recorder = BoundRecorder(id: uuid, address: address)
        XCTAssertTrue(recorder.matches(id: UUID(), address: "020304050607", serviceMatch: true))
        XCTAssertFalse(recorder.matches(id: UUID(), address: address, serviceMatch: false))
        XCTAssertFalse(recorder.matches(id: UUID(), address: "01:02:03:04:05:06", serviceMatch: true))
    }

    func testPlaceholderOrMissingAddressCannotSelectAnotherDevice() {
        for value in [nil, "", "00:00:00:00:00:00", "ff:ff:ff:ff:ff:ff", "invalid"] as [String?] {
            let recorder = BoundRecorder(id: uuid, address: value)
            XCTAssertFalse(recorder.matches(id: UUID(), address: value, serviceMatch: true))
        }
    }
}
