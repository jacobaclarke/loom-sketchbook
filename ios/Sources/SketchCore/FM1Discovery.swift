import Foundation

/// CoreMIDI's display name is a hint, not proof of what booted on the USB cable.
public struct FM1Discovery {
    public enum Route: Equatable { case usb(FM1Install.Port), bluetooth }
    public enum Scan: Equatable { case refresh, reopen, restartDrivers }
    public enum Transport: String { case usb, bluetooth, network, unknown }
    public enum Selection: Equatable {
        case keepBluetooth(recheckWhenIdle: Bool), wired, probe, wireless, none
    }

    public static func select(hasWired: Bool, hasProbe: Bool, confirmedBluetooth: Bool,
                              transferring: Bool, updating: Bool) -> Selection {
        if !updating && confirmedBluetooth && (!hasWired || transferring) {
            return .keepBluetooth(recheckWhenIdle: hasWired)
        }
        if hasWired { return .wired }
        if hasProbe { return .probe }
        return updating ? .none : .wireless
    }

    public static func transport(names: String, driver: String) -> Transport {
        let owner = driver.lowercased(), name = names.lowercased()
        if owner.contains("network") || owner.contains("rtpmidi") || name.contains("network") { return .network }
        if owner.contains("bluetooth") || owner.contains("blemidi") || name.contains("bluetooth") { return .bluetooth }
        return owner.contains("usb") ? .usb : .unknown
    }

    // The normal FM-1 advertisement and base firmware spelling use the same suffix.
    private static let bluetoothPattern = #"(?:fm-1 |fm1-)[a-f0-9]{4}"#

    public static func bluetoothName(_ label: String) -> String? {
        let name = label.lowercased().replacingOccurrences(of: "‑", with: "-")
        guard let match = name.range(of: #"\b"# + bluetoothPattern + #"\b"#, options: .regularExpression) else { return nil }
        return "fm-1 " + name[match].suffix(4)
    }

    public static func bluetoothTarget(advertisements: [UUID: String], remembered: String?) -> UUID? {
        let matches = advertisements.filter { _, label in
            let label = label.lowercased().replacingOccurrences(of: "‑", with: "-")
            guard label.range(of: "^" + bluetoothPattern + "$", options: .regularExpression) == label.startIndex..<label.endIndex,
                  let name = bluetoothName(label) else { return false }
            return remembered == nil || remembered == name
        }
        return matches.count == 1 ? matches.first?.key : nil
    }

    public static func route(names: String, driver: String, manufacturer: String, recovery: Bool = false) -> Route? {
        let name = names.lowercased().replacingOccurrences(of: "‑", with: "-")
        let transport = transport(names: name, driver: driver)
        guard transport != .network, !name.contains("loom-8 sd") else { return nil }
        let loom = name.contains("loom-8")
        let fm1 = bluetoothName(name) != nil
        if transport == .bluetooth { return loom || fm1 ? .bluetooth : nil }
        if fm1 && !loom { return .bluetooth }
        if name.contains("felucca update") { return .usb(.loader) }
        if loom { return .usb(.loom) }
        // A truncated or generic port on this specific manufacturer's USB driver
        // can be queried, but never authorizes an update or a sketch transfer.
        let vendor = manufacturer.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let felucca = vendor == "hugelton instruments"
        if transport == .usb, felucca,
           name.contains("felucca") || name.contains("usb midi") || name.contains("usb-midi") {
            return .usb(.loader)
        }
        // iOS may first publish only a port number. An unlabelled USB pair is
        // eligible for an identity probe only while a verified package is saved.
        guard recovery else { return nil }
        if felucca && name.contains("felucca") { return .usb(.probe) }
        guard transport == .usb, felucca || ["", "unknown", "generic", "loom-8"].contains(vendor) else { return nil }
        return .usb(.probe)
    }

    private var lastPhase: FM1Install.Phase?
    private var scanAt = 0.0
    private var reopenAt = 0.0
    private var restartAt = Double.infinity
    private var alternate = false
    public init() {}

    public mutating func bound(now: Double) {
        reopenAt = now + 4
        alternate = false
    }

    /// Retry a missing setup notification and eventually refresh even a reused
    /// endpoint reference. Never tear down a working data or sketch transfer.
    public mutating func scan(phase: FM1Install.Phase?, pendingUnidentified: Bool, now: Double) -> Scan? {
        if lastPhase != phase {
            lastPhase = phase
            scanAt = 0
            reopenAt = now + 4
            // Unlike a port reopen, a driver rescan is system-wide. Allow one
            // per explicit reboot, never during a write or unattended recovery.
            restartAt = phase == .findLoader || phase == .verify ? now + 8 : .infinity
        }
        guard phase == .findLoader || phase == .verify || (phase == nil && pendingUnidentified),
              now >= scanAt else { return nil }
        scanAt = now + 1
        if now >= restartAt {
            restartAt = .infinity
            reopenAt = now + 4
            return .restartDrivers
        }
        if now >= reopenAt {
            reopenAt = now + 4
            return .reopen
        }
        return .refresh
    }

    /// On a cold restart the previous name may still be cached. Ask for the
    /// other identity too, but only when recovering a previously saved package.
    public mutating func query(port: FM1Install.Port, pending: Bool) -> [UInt8] {
        defer { alternate = pending && !alternate }
        if pending && alternate { return (port == .loom ? FM1Install.Port.loader : .loom).identityQuery }
        return port.identityQuery
    }
}
