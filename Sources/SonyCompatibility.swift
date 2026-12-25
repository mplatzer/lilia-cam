import Foundation

/// A conservative list of camera names that are relevant to the legacy
/// Imaging Edge Mobile workflow, not a claim of LiliaCam compatibility.
enum SonyCompatibility {
    static let verified: Set<String> = ["ZV-1A"]
    static let candidates: Set<String> = [
        "ZV-1", "ZV-E10", "DSC-RX100M6", "DSC-RX100M7", "DSC-RX100M7A",
        "ILCE-7RM4", "ILCE-7RM4A", "ILCE-9", "ILCE-9M2", "ILCE-7M3",
        "ILCE-6400", "ILCE-6400A", "ILCE-6100", "ILCE-6600", "ILCE-7C",
        "DSC-RX0M2", "DSC-RX10M4"
    ]
    static func canonical(_ name: String) -> String {
        var clean = name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if clean.hasPrefix("SONY ") { clean = String(clean.dropFirst(5)) }
        if clean.hasPrefix("RX100M") || clean.hasPrefix("RX10M") || clean.hasPrefix("RX0M") {
            return "DSC-" + clean
        }
        return clean
    }
    static func isVerified(_ name: String) -> Bool { verified.contains(canonical(name)) }
    static func isKnownCandidate(_ name: String) -> Bool {
        let model = canonical(name)
        return verified.contains(model) || candidates.contains(model)
    }
    // A name alone is not proof of protocol support. Unknown devices need
    // either the observed Sony camera advertising prefix or CC00 advertising.
    static func isDiscoveryCandidate(name: String, manufacturer: Data, advertisesCC00: Bool) -> Bool {
        let prefix = Data([0x2d, 0x01, 0x03, 0x00])
        return isKnownCandidate(name) || manufacturer.starts(with: prefix) || advertisesCC00
    }
    static func modelFromSSID(_ ssid: String) -> String? {
        guard ssid.hasPrefix("DIRECT-"), let separator = ssid.firstIndex(of: ":") else { return nil }
        let name = String(ssid[ssid.index(after: separator)...])
        return isKnownCandidate(name) ? canonical(name) : nil
    }
}

/// Keep each camera's successful imports separate. Only the previously
/// remembered BLE camera inherits the 0.5.0 single-camera ledger.
struct CameraLedger {
    let defaults: UserDefaults
    static let previousLedger = "sonyPhotoImportLedger.v2"
    static let previousCamera = "sonyPreferredCamera.v1"
    static let migrationOwner = "sonyLedgerMigrationOwner.v3"
    private func key(_ id: UUID) -> String { "sonyPhotoImportLedger.v3." + id.uuidString }
    func migrateLegacyIfNeeded() {
        guard defaults.string(forKey: Self.migrationOwner) == nil else { return }
        guard let value = defaults.string(forKey: Self.previousCamera),
              let id = UUID(uuidString: value) else {
            defaults.set("unassigned", forKey: Self.migrationOwner)
            return
        }
        let old = defaults.stringArray(forKey: Self.previousLedger) ?? []
        let next = Set(old).union(defaults.stringArray(forKey: key(id)) ?? [])
        defaults.set(Array(next), forKey: key(id))
        defaults.set(id.uuidString, forKey: Self.migrationOwner)
    }
    func load(_ id: UUID) -> Set<String> { Set(defaults.stringArray(forKey: key(id)) ?? []) }
    func save(_ values: Set<String>, for id: UUID) { defaults.set(Array(values), forKey: key(id)) }
}

struct VideoTransferProgress: Sendable, Equatable {
    let received: Int64
    let expected: Int64
    let elapsed: TimeInterval
    var fraction: Double? {
        guard expected > 0 else { return nil }
        return min(1, max(0, Double(received) / Double(expected)))
    }
    var remainingSeconds: TimeInterval? {
        guard expected > 0, received > 0, elapsed >= 2 else { return nil }
        return max(0, Double(expected - received) * elapsed / Double(received))
    }
}

// German is the development language; English strings are shipped in
// Localizable.strings. Dynamic values use positional Foundation formatting.
func tr(_ key: String, _ arguments: CVarArg...) -> String {
    let localized = NSLocalizedString(key, bundle: .main, value: key, comment: "")
    return arguments.isEmpty ? localized : String(format: localized, locale: Locale.current, arguments: arguments)
}
