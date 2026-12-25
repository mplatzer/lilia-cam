import Foundation

/// The ZV-1A's observed WLAN handoff frame: one length byte (the
/// remaining frame length), two zero bytes, then printable ASCII.
/// A bare printable value is accepted for compatibility with older models.
enum SonyBLEWiFi {
    static func isReadyStatus(_ data: Data) -> Bool {
        data == Data([0x04, 0x00, 0x00, 0x01, 0x00])
    }

    private static func text(_ data: Data) -> String? {
        let bytes = Array(data)
        let payload: ArraySlice<UInt8>
        if bytes.count >= 4, bytes[1] == 0, bytes[2] == 0 {
            guard Int(bytes[0]) == bytes.count - 1 else { return nil }
            payload = bytes.dropFirst(3)
        } else {
            payload = bytes[...]
        }
        guard !payload.isEmpty, payload.allSatisfy({ (32...126).contains($0) }) else { return nil }
        return String(bytes: payload, encoding: .ascii)
    }

    static func ssid(_ data: Data) -> String? {
        guard let value = text(data), value.hasPrefix("DIRECT-"),
              (8...32).contains(value.utf8.count) else { return nil }
        return value
    }

    static func passphrase(_ data: Data) -> String? {
        guard let value = text(data), (8...63).contains(value.utf8.count) else { return nil }
        return value
    }
}
