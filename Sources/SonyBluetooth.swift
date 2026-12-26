import Foundation
import SwiftUI
import CoreBluetooth
import NetworkExtension

struct NearbySony: Identifiable {
    let id: UUID
    let name: String
    let strength: Int
}

struct SonyGATTService: Identifiable {
    let id: String
    var characteristics: [String] = []
}

// The scanner and all delegate callbacks run on the main queue.
final class SonyBluetooth: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published private(set) var devices: [NearbySony] = []
    @Published private(set) var services: [SonyGATTService] = []
    @Published private(set) var status = tr("Bluetooth-Suche starten")
    @Published private(set) var scanning = false
    @Published private(set) var connected = false
    @Published private(set) var wifiSSID: String?
    @Published private(set) var hasPassword = false
    @Published private(set) var canWake = false
    @Published private(set) var waking = false
    @Published private(set) var joining = false
    @Published private(set) var wifiJoinRequested = false
    @Published private(set) var connecting = false
    @Published private(set) var diagnostics: [String] = []
    @Published private(set) var automaticRunning = false
    private var automaticCompletion: ((Bool) -> Void)?
    private var automaticTimeout: DispatchWorkItem?
    var preferredID: UUID? {
        UserDefaults.standard.string(forKey: "sonyPreferredCamera.v1").flatMap { UUID(uuidString: $0) }
    }
    @Published private(set) var selectedID: UUID?
    @Published private(set) var selectedModel: String?
    // Only track a network applied or already associated during this app's
    // own BLE session. iOS will remove only configurations this app added.
    private var sessionSSID: String?
    var preferredModel: String? { UserDefaults.standard.string(forKey: "sonyPreferredModel.v1") }

    func endSession() {
        let ssid = sessionSSID
        stop()
        sessionSSID = nil
        selectedID = nil
        selectedModel = nil
        if let ssid { NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid) }
        status = tr("Kamerasitzung beendet.")
    }

    func startAutomatic(completion: @escaping (Bool) -> Void) {
        guard !automaticRunning, !joining else { return }
        scan()
        automaticRunning = true
        automaticCompletion = completion
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.automaticRunning else { return }
            self.status = tr("Zeitlimit beim Verbinden. Bitte erneut versuchen.")
            self.finishAutomatic(false)
        }
        automaticTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 100, execute: timeout)
        if let central, [CBManagerState.poweredOff, .unauthorized, .unsupported].contains(central.state) {
            finishAutomatic(false)
        }
    }

    private func finishAutomatic(_ success: Bool) {
        guard automaticRunning else { return }
        automaticTimeout?.cancel()
        automaticTimeout = nil
        let completion = automaticCompletion
        automaticCompletion = nil
        automaticRunning = false
        if !success {
            let failure = status
            stop()
            status = failure
        }
        completion?(success)
    }

    private func scanEnded() {
        finishScan()
        guard automaticRunning else { return }
        if let preferredID {
            if let device = devices.first(where: { $0.id == preferredID }) { connect(device); return }
            status = tr("Deine bisherige Sony wurde nicht gefunden. Bitte Kamera manuell auswählen.")
        } else {
            let cameras = devices.filter { SonyCompatibility.isVerified($0.name) || SonyCompatibility.isKnownCandidate($0.name) }
            if cameras.count == 1 && devices.count == 1 { connect(cameras[0]); return }
            if !devices.isEmpty { status = tr("Bitte wähle deine Sony einmal manuell aus.") }
        }
        finishAutomatic(false)
    }
    private var diagnosticStart = ProcessInfo.processInfo.systemUptime
    private var handoffFailed = false
    private var autoWake = false
    private var statusReadAttempted = false
    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var active: CBPeripheral?
    private var wifiCharacteristics: [String: CBCharacteristic] = [:]
    private var wifiPassword: String?
    private var wifiStatusCharacteristic: CBCharacteristic?
    private enum HandoffPhase { case idle, waitingForStatus, readingSSID, readingPassword, ready }
    private var phase: HandoffPhase = .idle
    private var handoffTimeout: DispatchWorkItem?
    private var handoffGeneration = UUID()
    private var resubscribing = false
    private var wantsScan = false
    private var scanTimeout: DispatchWorkItem?
    private var connectionTimeout: DispatchWorkItem?

    private func record(_ message: String) {
        let elapsed = ProcessInfo.processInfo.systemUptime - diagnosticStart
        diagnostics.append(String(format: "%.2f s  %@", elapsed, message))
        if diagnostics.count > 40 { diagnostics.removeFirst() }
    }

    private func errorCode(_ error: Error?) -> String {
        guard let error = error as NSError? else { return tr("kein iOS-Fehlercode") }
        return "\(error.domain) #\(error.code)"
    }

    func scan() {
        stop()
        diagnostics.removeAll()
        devices.removeAll()
        peripherals.removeAll()
        services.removeAll()
        wifiSSID = nil
        wifiPassword = nil
        hasPassword = false
        wantsScan = true
        status = tr("Bluetooth wird vorbereitet …")
        if let central { updateState(central) }
        else { central = CBCentralManager(delegate: self, queue: .main) }
    }

    private func updateState(_ manager: CBCentralManager) {
        switch manager.state {
        case .poweredOn:
            if wantsScan {
                wantsScan = false
                scanning = true
                status = tr("Sony-Kameras in der Nähe werden gesucht …")
                manager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
                let work = DispatchWorkItem { [weak self] in self?.scanEnded() }
                scanTimeout = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
            }
        case .unauthorized: status = tr("Bitte Bluetooth-Zugriff für LiliaCam erlauben."); finishAutomatic(false)
        case .poweredOff: status = tr("Bitte Bluetooth in den iPhone-Einstellungen einschalten."); finishAutomatic(false)
        case .unsupported: status = tr("Bluetooth LE wird nicht unterstützt."); finishAutomatic(false)
        case .resetting, .unknown: status = tr("Bluetooth wird vorbereitet …")
        @unknown default: status = tr("Bluetooth nicht verfügbar.")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) { updateState(central) }

    private func finishScan() {
        central?.stopScan()
        scanning = false
        scanTimeout?.cancel()
        scanTimeout = nil
        status = devices.isEmpty ? tr("Keine Sony gefunden. Kopplungsmodus der Kamera öffnen.") : tr("Wähle deine Kamera aus.")
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? ""
        let bytes = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data ?? Data()
        let advertised = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []) +
                         (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
        guard SonyCompatibility.isDiscoveryCandidate(name: localName, manufacturer: bytes,
              advertisesCC00: advertised.contains { matches($0, code: "CC00") }) ||
              peripheral.identifier == preferredID else { return }
        peripherals[peripheral.identifier] = peripheral
        let device = NearbySony(id: peripheral.identifier, name: localName.isEmpty ? "Sony-Kamera" : localName, strength: RSSI.intValue)
        if let index = devices.firstIndex(where: { $0.id == device.id }) { devices[index] = device }
        else { devices.append(device) }
        // A previously successful camera is unambiguous. For the first
        // connection, wait for the full scan to avoid picking the wrong Sony.
        if automaticRunning, scanning, preferredID == device.id { connect(device) }
    }

    func connect(_ device: NearbySony) {
        guard let peripheral = peripherals[device.id], let central, central.state == .poweredOn else { return }
        guard !connecting, !joining else { return }
        // Changing hardware ends the previous app-owned network session.
        if let ssid = sessionSSID, let old = selectedID, old != device.id {
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
            sessionSSID = nil
        }
        selectedID = device.id
        selectedModel = SonyCompatibility.canonical(device.name)
        finishScan()
        resetHandoff()
        if let existing = active { central.cancelPeripheralConnection(existing) }
        diagnostics.removeAll()
        diagnosticStart = ProcessInfo.processInfo.systemUptime
        autoWake = true
        record(tr("BLE-Verbindung angefordert"))
        active = peripheral
        connected = false
        connecting = true
        services.removeAll()
        wifiCharacteristics.removeAll()
        wifiSSID = nil
        wifiPassword = nil
        hasPassword = false
        status = tr("Verbinde mit %@ …", device.name)
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
        connectionTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self, let peripheral, self.active?.identifier == peripheral.identifier, !self.connected else { return }
            self.connecting = false
            self.active = nil
            self.central?.cancelPeripheralConnection(peripheral)
            self.record(tr("Zeitlimit beim Verbinden"))
            self.status = tr("Bluetooth-Verbindung nicht möglich. Kopplung an der Kamera bestätigen.")
            self.finishAutomatic(false)
        }
        connectionTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard active?.identifier == peripheral.identifier else { central.cancelPeripheralConnection(peripheral); return }
        connectionTimeout?.cancel()
        connecting = false
        connected = true
        record(tr("BLE verbunden"))
        status = tr("Bluetooth verbunden. Kameradienste werden geprüft …")
        peripheral.discoverServices(nil)
        let discoveryTimeout = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self, let peripheral, self.active?.identifier == peripheral.identifier,
                  self.autoWake else { return }
            self.failHandoff(tr("Zeitlimit bei CC00-Dienstsuche."))
        }
        connectionTimeout = discoveryTimeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: discoveryTimeout)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard active?.identifier == peripheral.identifier else { return }
        connectionTimeout?.cancel()
        connecting = false
        connected = false
        active = nil
        record("BLE-Verbindung fehlgeschlagen: \(errorCode(error))")
        status = tr("Bluetooth-Verbindung fehlgeschlagen: %@", error?.localizedDescription ?? tr("Unbekannt"))
        finishAutomatic(false)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard active?.identifier == peripheral.identifier else { return }
        connectionTimeout?.cancel()
        connected = false
        connecting = false
        active = nil
        canWake = false
        wifiCharacteristics.removeAll()
        wifiStatusCharacteristic = nil
        autoWake = false
        record("BLE getrennt: \(errorCode(error))")
        // The real IEM session disconnected about one second after reading
        // the passphrase. Keep complete credentials briefly in memory so
        // the system Wi-Fi join can finish after the BLE link closes.
        if phase == .ready || joining || wifiJoinRequested { return }
        if waking {
            failHandoff(tr("Bluetooth getrennt: %@ (%@).", phaseLabel, errorCode(error)))
        } else if !handoffFailed {
            status = tr("Bluetooth getrennt.")
            finishAutomatic(false)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard active?.identifier == peripheral.identifier else { return }
        if let error { failHandoff(tr("Dienstsuche fehlgeschlagen: %@", errorCode(error))); return }
        let found = peripheral.services ?? []
        services = found.map { SonyGATTService(id: $0.uuid.uuidString) }
        status = tr("Bluetooth verbunden · %ld Dienste", found.count)
        record("\(found.count) Dienste gefunden")
        // Prioritize CC00 so the explicit wake request can be sent promptly.
        let ordered = found.filter { matches($0.uuid, code: "CC00") } +
                      found.filter { !matches($0.uuid, code: "CC00") }
        if !found.contains(where: { matches($0.uuid, code: "CC00") }) {
            failHandoff(tr("Sony-WLAN-Dienst CC00 fehlt."))
        }
        for service in ordered { peripheral.discoverCharacteristics(nil, for: service) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard active?.identifier == peripheral.identifier else { return }
        if let error {
            if matches(service.uuid, code: "CC00") {
                failHandoff(tr("CC00-Suche fehlgeschlagen: %@", errorCode(error)))
            }
            return
        }
        let chars = service.characteristics ?? []
        if let index = services.firstIndex(where: { $0.id == service.uuid.uuidString }) {
            var updated = services[index]
            updated.characteristics = chars.map { characteristic in
                var properties: [String] = []
                if characteristic.properties.contains(.read) { properties.append("R") }
                if characteristic.properties.contains(.write) { properties.append("W") }
                if characteristic.properties.contains(.writeWithoutResponse) { properties.append("WNR") }
                if characteristic.properties.contains(.notify) { properties.append("N") }
                if characteristic.properties.contains(.indicate) { properties.append("I") }
                return characteristic.uuid.uuidString + " (" + properties.joined(separator: ",") + ")"
            }
            services[index] = updated
        }
        // The owner's IEM capture showed a standard notification subscription,
        // followed by a five-byte status and two credential reads. Public Sony
        // BLE documentation identifies the likely UUIDs as CC05/CC06/CC07.
        // Discover by UUID, never hard-code device-specific ATT handles.
        guard matches(service.uuid, code: "CC00") else { return }
        connectionTimeout?.cancel()
        for characteristic in chars {
            if matches(characteristic.uuid, code: "CC05"),
               characteristic.properties.contains(.notify) {
                wifiStatusCharacteristic = characteristic
            }
            if characteristic.properties.contains(.read) {
                for code in ["CC06", "CC07"] where matches(characteristic.uuid, code: code) {
                    wifiCharacteristics[code] = characteristic
                }
            }
        }
        canWake = wifiStatusCharacteristic != nil && wifiCharacteristics["CC06"] != nil &&
                  wifiCharacteristics["CC07"] != nil
        record("CC00: Status \(wifiStatusCharacteristic != nil ? "OK" : "fehlt"), SSID \(wifiCharacteristics["CC06"] != nil ? "OK" : "fehlt"), Passwort \(wifiCharacteristics["CC07"] != nil ? "OK" : "fehlt")")
        if canWake {
            status = tr("Sony verbunden. Bereit zum Aufwecken.")
            if autoWake {
                autoWake = false
                wakeAndJoin()
            }
        } else {
            failHandoff(tr("Sony-WLAN-Charakteristiken fehlen."))
        }
    }

    private func matches(_ uuid: CBUUID, code: String) -> Bool {
        let value = uuid.uuidString.uppercased()
        return value == code || value == "8000\(code)-\(code)-FFFF-FFFF-FFFFFFFFFFFF"
    }

    func wakeAndJoin() {
        guard let active, connected, canWake, !waking, !joining,
              let statusCharacteristic = wifiStatusCharacteristic else { return }
        resetHandoff(clearCharacteristics: false)
        waking = true
        phase = .waitingForStatus
        record(tr("CC05: WLAN-Status abonnieren"))
        status = tr("Kamera wird aufgeweckt. Kopplung bei Aufforderung bestätigen …")
        let generation = handoffGeneration
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.handoffGeneration == generation, self.waking else { return }
            self.failHandoff(tr("Zeitlimit: %@. Kamera prüfen und erneut suchen.", self.phaseLabel))
        }
        handoffTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: timeout)

        // CoreBluetooth writes the standard CCCD notification setting itself.
        // No Sony-specific characteristic write or guessed wake command.
        if statusCharacteristic.isNotifying {
            // Start a fresh subscription for an explicit new wake attempt.
            resubscribing = true
            active.setNotifyValue(false, for: statusCharacteristic)
        } else {
            active.setNotifyValue(true, for: statusCharacteristic)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard active?.identifier == peripheral.identifier,
              characteristic == wifiStatusCharacteristic else { return }
        if let error {
            record("CC05: Abo-Fehler \(errorCode(error))")
            if phase == .waitingForStatus {
                failHandoff(tr("Bluetooth-Status konnte nicht aktiviert werden: %@", errorCode(error)))
            }
            return
        }
        record("CC05: Abo \(characteristic.isNotifying ? "aktiv" : "inaktiv")")
        guard phase == .waitingForStatus else { return }
        if resubscribing && !characteristic.isNotifying {
            // Completion of the explicit unsubscribe before resubscribing.
            resubscribing = false
            peripheral.setNotifyValue(true, for: characteristic)
        } else if !characteristic.isNotifying {
            failHandoff(tr("Sony-Benachrichtigungen wurden nicht aktiviert."))
        } else if characteristic.properties.contains(.read) {
            // A ready notification may have been missed; read the same status
            // once after allowing the normal IEM-like notification to arrive.
            let generation = handoffGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak peripheral] in
                guard let self, let peripheral, self.handoffGeneration == generation,
                      self.active?.identifier == peripheral.identifier,
                      self.phase == .waitingForStatus, !self.statusReadAttempted else { return }
                self.statusReadAttempted = true
                self.record(tr("CC05: Status zusätzlich lesen"))
                peripheral.readValue(for: characteristic)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard active?.identifier == peripheral.identifier, waking,
              let service = characteristic.service, matches(service.uuid, code: "CC00") else { return }
        guard matches(characteristic.uuid, code: "CC05") ||
              matches(characteristic.uuid, code: "CC06") ||
              matches(characteristic.uuid, code: "CC07") else { return }
        let code = ["CC05", "CC06", "CC07"].first { matches(characteristic.uuid, code: $0) } ?? "?"
        if let error {
            record("\(code): Lesefehler \(errorCode(error))")
            // If the optional read is rejected, the notification may still arrive.
            if code != "CC05" || !statusReadAttempted {
                failHandoff(tr("Bluetooth-Lesen fehlgeschlagen: %@ %@", code, errorCode(error)))
            }
            return
        }
        guard let value = characteristic.value else {
            record("\(code): keine Daten")
            return
        }
        // Never log SSID, passphrase or raw credential bytes.
        if code == "CC05" {
            let isStatusFrame = value.count == 5 && value.prefix(3) == Data([0x04, 0x00, 0x00])
            let statusBytes = isStatusFrame ? value.map { String(format: "%02X", Int($0)) }.joined(separator: " ") : "unbekanntes Format"
            record("CC05: Status \(statusBytes) (\(value.count) B)")
        } else {
            record("\(code): Antwort (\(value.count) B)")
        }

        // Match the exact ready-status observed in the local successful IEM
        // trace. Requests are serialized as in that trace.
        if phase == .waitingForStatus, matches(characteristic.uuid, code: "CC05") {
            guard SonyBLEWiFi.isReadyStatus(value) else {
                status = tr("Sony-Status empfangen. Warte auf WLAN-Bereitschaft …")
                return
            }
            guard let ssidCharacteristic = wifiCharacteristics["CC06"] else {
                failHandoff(tr("Sony-WLAN-Name ist nicht lesbar.")); return
            }
            phase = .readingSSID
            status = tr("WLAN ist bereit. Zugangsdaten werden gelesen …")
            record(tr("CC06: SSID lesen"))
            peripheral.readValue(for: ssidCharacteristic)
        } else if phase == .readingSSID, matches(characteristic.uuid, code: "CC06") {
            guard let ssid = SonyBLEWiFi.ssid(value),
                  let passwordCharacteristic = wifiCharacteristics["CC07"] else {
                failHandoff(tr("WLAN-Name nicht im erwarteten Format.")); return
            }
            wifiSSID = ssid
            if let model = SonyCompatibility.modelFromSSID(ssid) { selectedModel = model }
            phase = .readingPassword
            record(tr("CC07: Passwort lesen"))
            peripheral.readValue(for: passwordCharacteristic)
        } else if phase == .readingPassword, matches(characteristic.uuid, code: "CC07") {
            guard let passphrase = SonyBLEWiFi.passphrase(value) else {
                failHandoff(tr("WLAN-Passwort nicht im erwarteten Format.")); return
            }
            wifiPassword = passphrase
            hasPassword = true
            phase = .ready
            waking = false
            handoffTimeout?.cancel()
            record(tr("WLAN-Zugangsdaten vollständig"))
            status = tr("WLAN-Daten empfangen.")
            // The user's explicit wake-and-join action also requests Wi-Fi.
            joinWiFi()
            // IEM explicitly closed its BLE session approximately one second
            // after receiving the credentials. Release our own connection too.
            let generation = handoffGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak peripheral] in
                guard let self, let peripheral, self.handoffGeneration == generation,
                      self.active?.identifier == peripheral.identifier, self.phase == .ready else { return }
                self.record(tr("BLE regulär freigeben"))
                self.central?.cancelPeripheralConnection(peripheral)
            }
        }
    }

    func joinWiFi() {
        guard !joining, let ssid = wifiSSID, let password = wifiPassword else { return }
        joining = true
        record(tr("iOS-WLAN-Beitritt angefordert"))
        status = tr("iOS fragt nach der WLAN-Verbindung …")
        let config = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        config.joinOnce = true
        let generation = handoffGeneration
        NEHotspotConfigurationManager.shared.apply(config) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.handoffGeneration == generation else { return }
                self.joining = false
                if let error = error as NSError?,
                   !(error.domain == NEHotspotConfigurationErrorDomain && error.code == NEHotspotConfigurationError.alreadyAssociated.rawValue) {
                    self.record("WLAN-Beitritt: \(self.errorCode(error))")
                    self.status = tr("WLAN-Beitritt nicht möglich (%ld). Hotspot Configuration in Xcode prüfen oder WLAN manuell in den Einstellungen verbinden.", error.code)
                    self.finishAutomatic(false)
                } else {
                    self.record(tr("WLAN-Beitritt akzeptiert"))
                    self.sessionSSID = ssid
                    self.wifiJoinRequested = true
                    self.status = tr("WLAN-Beitritt akzeptiert.")
                    if let id = self.selectedID {
                        // 0.5.0 migration must happen before overwriting the old camera.
                        CameraLedger(defaults: .standard).migrateLegacyIfNeeded()
                        UserDefaults.standard.set(id.uuidString, forKey: CameraLedger.previousCamera)
                        if let model = self.selectedModel {
                            UserDefaults.standard.set(model, forKey: "sonyPreferredModel.v1")
                        }
                    }
                    self.wifiPassword = nil
                    self.hasPassword = false
                    self.finishAutomatic(true)
                }
            }
        }
    }

    private var phaseLabel: String {
        switch phase {
        case .idle: return tr("noch kein WLAN-Austausch")
        case .waitingForStatus: return tr("warte auf CC05-WLAN-Status")
        case .readingSSID: return tr("warte auf CC06-SSID")
        case .readingPassword: return tr("warte auf CC07-Passwort")
        case .ready: return tr("WLAN-Daten vollständig")
        }
    }

    private func failHandoff(_ message: String) {
        record("Fehler: \(message)")
        handoffFailed = true
        autoWake = false
        connectionTimeout?.cancel()
        handoffTimeout?.cancel()
        phase = .idle
        resubscribing = false
        waking = false
        wifiSSID = nil
        wifiPassword = nil
        hasPassword = false
        status = message
        finishAutomatic(false)
    }

    private func resetHandoff(clearCharacteristics: Bool = true) {
        handoffTimeout?.cancel()
        handoffGeneration = UUID()
        handoffFailed = false
        autoWake = false
        statusReadAttempted = false
        phase = .idle
        resubscribing = false
        waking = false
        joining = false
        wifiJoinRequested = false
        wifiSSID = nil
        wifiPassword = nil
        hasPassword = false
        if clearCharacteristics {
            canWake = false
            wifiStatusCharacteristic = nil
            wifiCharacteristics.removeAll()
        }
    }

    func stop() {
        automaticTimeout?.cancel()
        automaticTimeout = nil
        automaticCompletion = nil
        automaticRunning = false
        wantsScan = false
        scanTimeout?.cancel()
        connectionTimeout?.cancel()
        central?.stopScan()
        scanning = false
        connecting = false
        resetHandoff()
        if let active { central?.cancelPeripheralConnection(active) }
        active = nil
        connected = false
    }

}

struct SonyBluetoothView: View {
    @ObservedObject var bluetooth: SonyBluetooth
    @Environment(\.dismiss) private var dismiss
    let onOpenGallery: (UUID?, String?, String?) -> Void
    @State private var manualIP = ""
    let onEndSession: () -> Void
    let sessionOpen: Bool
    let resolvedEndpoint: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(tr("Erstkopplung: Sony einschalten, Bluetooth aktivieren, Verbindung während AUS erlauben und Kopplung im Kameramenü öffnen. Kamera unten auswählen und Kopplungsanfragen bestätigen.")).font(.callout)
                    Text(tr("Wenn die direkte Kopplung noch nicht klappt, kann Imaging Edge Mobile vorübergehend zur Erstkopplung verwendet werden. Danach IEM schließen.")).font(.caption).foregroundStyle(.secondary)
                    Button {
                        bluetooth.scan()
                    } label: {
                        Label(bluetooth.scanning ? tr("Suche läuft …") : tr("Sony suchen"), systemImage: "antenna.radiowaves.left.and.right")
                    }.disabled(bluetooth.scanning || bluetooth.connecting || bluetooth.waking || bluetooth.joining)
                    Text(bluetooth.status).foregroundStyle(.secondary).font(.footnote)
                } header: { Text(tr("Bluetooth-Verbindung")) }

                if !bluetooth.devices.isEmpty {
                    Section(tr("Gefundene Kameras")) {
                        ForEach(bluetooth.devices) { device in
                            Button { bluetooth.connect(device) } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(device.name)
                                        Text(SonyCompatibility.isVerified(device.name) ? tr("Getestetes Modell") : tr("Experimentelles Modell"))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("\(device.strength) dBm").font(.caption).foregroundStyle(.secondary)
                                }
                            }.disabled(bluetooth.connected || bluetooth.connecting || bluetooth.waking || bluetooth.joining)
                        }
                    }
                }
                if bluetooth.connected || bluetooth.wifiSSID != nil || bluetooth.wifiJoinRequested {
                    Section(tr("Bluetooth & WLAN")) {
                        if bluetooth.connected {
                            Button {
                                bluetooth.wakeAndJoin()
                            } label: {
                                Label(bluetooth.waking ? tr("Kamera wird aufgeweckt …") : tr("Kamera aufwecken & WLAN verbinden"),
                                      systemImage: "wifi")
                            }
                            .disabled(!bluetooth.canWake || bluetooth.waking || bluetooth.joining)
                        }
                        if let ssid = bluetooth.wifiSSID { Text(ssid).font(.caption).textSelection(.enabled) }
                        if bluetooth.hasPassword { Text(tr("WLAN-Zugangsdaten empfangen")).font(.caption).foregroundStyle(.secondary) }
                        if bluetooth.joining { ProgressView(tr("WLAN wird verbunden …")) }
                        if bluetooth.hasPassword && !bluetooth.joining {
                            Button(tr("WLAN-Verbindung erneut versuchen")) { bluetooth.joinWiFi() }
                        }
                        
                        Text(tr("Die WLAN-Verbindung muss vom iPhone erlaubt werden.")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section(tr("Manuelle Verbindung")) {
                    TextField(tr("Kamera-IP (optional)"), text: $manualIP)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button(tr("Fotos & Videos über WLAN öffnen")) {
                        let address = manualIP.trimmingCharacters(in: .whitespacesAndNewlines)
                        dismiss()
                        onOpenGallery(nil, nil, address.isEmpty ? nil : address)
                    }
                        .disabled(bluetooth.connecting || bluetooth.waking || bluetooth.joining)
                    Text(tr("Wenn das iPhone bereits mit dem Kamera-WLAN verbunden ist.")).font(.caption).foregroundStyle(.secondary)
                }
                if let resolvedEndpoint {
                    Section(tr("Erkannter UPnP-Endpunkt")) {
                        Text(resolvedEndpoint).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                if sessionOpen {
                    Section {
                        Button(tr("Kamerasitzung beenden"), role: .destructive) { dismiss(); onEndSession() }
                    }
                }
                Section(tr("Kompatibilität")) {
                    Text(tr("Sony ZV-1A: auf echter Kamera getestet. Andere Sony-Modelle sind experimentell; JPEG/MP4 nur bei kompatiblem Kameraprotokoll."))
                        .font(.caption)
                }
                if !bluetooth.diagnostics.isEmpty {
                    Section(tr("Diagnose · 0.7.0")) {
                        Text(bluetooth.diagnostics.joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                if !bluetooth.services.isEmpty {
                    Section(tr("Erkannte Bluetooth-Dienste")) {
                        ForEach(bluetooth.services) { service in
                            DisclosureGroup(service.id) {
                                ForEach(service.characteristics, id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) }
                            }.font(.caption.monospaced())
                        }
                    }
                }
            }
            .navigationTitle("Sony Bluetooth")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(tr("Fertig")) { dismiss() } } }
        }
        // Do not cancel the successful WLAN handoff when the sheet closes.
        .interactiveDismissDisabled(bluetooth.joining || bluetooth.waking || bluetooth.connecting)
        .onDisappear {
            if !bluetooth.wifiJoinRequested { bluetooth.stop() }
        }
        .onChange(of: bluetooth.wifiJoinRequested) { _, ready in
            if ready { dismiss(); onOpenGallery(bluetooth.selectedID, bluetooth.selectedModel, nil) }
        }
    }
}
