#if os(iOS)
import CoreBluetooth
import CoreMIDI
import Foundation
import SketchCore

/// Gets the peripheral online in CoreMIDI; MIDI still owns routing and the LOOM handshake.
@MainActor final class BluetoothMIDI: NSObject {
    private static let service = CBUUID(string: "03B80E5A-EDE8-4B33-A751-6CE34EC4C700")
    private static let rememberedKey = "lastConfirmedFM1BluetoothName"
    private var central: CBCentralManager?
    private var search: Task<Void, Never>?
    private var found: [UUID: (CBPeripheral, String)] = [:]
    private var pending: CBPeripheral?
    private var promoted = false
    private var enabled = false
    var refreshMIDI: () -> Void = {}
    var report: (String) -> Void = { _ in }

    func remember(_ name: String) {
        UserDefaults.standard.set(name, forKey: Self.rememberedKey)
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        if !enabled { stop(); return }
        // Don't request Bluetooth authorization on a launch that already has a MIDI route.
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main,
                                       options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
        startIfReady()
    }

    private func stop() {
        search?.cancel()
        search = nil
        central?.stopScan()
        found.removeAll()
        releasePeripheral()
    }

    private func releasePeripheral() {
        // Apple's handoff: release only this app's CoreBluetooth connection.
        // If CoreMIDI registered the peripheral, its connection is independent.
        if let pending { central?.cancelPeripheralConnection(pending) }
        pending = nil
        promoted = false
    }

    private func startIfReady() {
        guard enabled, let central, central.state == .poweredOn, search == nil else { return }
        search = Task { [weak self] in
            while !Task.isCancelled {
                self?.beginScan()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if self?.connectCandidate() == true {
                    // CoreMIDI normally notifies on registration. Also check for a
                    // late/quiet registration before relinquishing the BLE link.
                    for _ in 0..<20 {
                        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                        guard let self, self.pending != nil else { break }
                        if self.promoted { self.refreshMIDI() }
                    }
                    guard !Task.isCancelled else { return }
                    self?.releasePeripheral()
                }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }

    private func beginScan() {
        found.removeAll()
        central?.scanForPeripherals(withServices: [Self.service])
    }

    private func connectCandidate() -> Bool {
        central?.stopScan()
        defer { found.removeAll() }
        let remembered = UserDefaults.standard.string(forKey: Self.rememberedKey)
        guard let id = FM1Discovery.bluetoothTarget(advertisements: found.mapValues { $0.1 }, remembered: remembered),
              let (peripheral, _) = found[id], let central else { return false }
        pending = peripheral
        if peripheral.state == .connected { promote() }
        else { central.connect(peripheral) }
        return true
    }

    private func promote() {
        let result = MIDIBluetoothDriverActivateAllConnections()
        report("Bluetooth MIDI activation status=\(result)")
        guard result == noErr else { releasePeripheral(); return }
        promoted = true
        refreshMIDI()
    }
}

// The central is created with the main queue; delegate and MIDI work share the main actor.
extension BluetoothMIDI: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { startIfReady() }
        else { stop() }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard enabled, central.isScanning,
              advertisementData[CBAdvertisementDataIsConnectable] as? Bool != false,
              let label = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name else { return }
        found[peripheral.identifier] = (peripheral, label)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard enabled, pending === peripheral else { return }
        promote()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if pending === peripheral { releasePeripheral() }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if pending === peripheral { releasePeripheral() }
    }
}
#endif
