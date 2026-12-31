// Local adaptation for Soundcore Manager's single-device microphone.
import Foundation

public struct BoundRecorder: Equatable {
    public let id: UUID
    public let address: String?

    public init(id: UUID, address: String?) {
        self.id = id
        self.address = Self.normalized(address)
    }

    private static func normalized(_ address: String?) -> String? {
        guard let value = address?.uppercased()
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: ""),
            value.count == 12, value.allSatisfy({ $0.isHexDigit }),
            value != "000000000000", value != "FFFFFFFFFFFF" else { return nil }
        return value
    }

    // CoreBluetooth can replace a peripheral UUID. A name or RSSI alone
    // is never sufficient to select a different device for audio or cleanup.
    public func matches(id: UUID, address: String?, serviceMatch: Bool) -> Bool {
        let advertised = Self.normalized(address)
        if let expected = self.address, let advertised {
            return expected == advertised && (self.id == id || serviceMatch)
        }
        return self.id == id
    }
}
