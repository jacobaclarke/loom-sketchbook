#if os(iOS)
import AVFAudio
import CoreMIDI
import Foundation
import SketchCore

/// Bind one source/destination pair from the same entity.
@MainActor final class MIDI {
    private typealias Route = FM1Discovery.Route
    var report: (String) -> Void = { _ in }
    var changed: (String?, FM1Install.Port?, Bool) -> Void = { _, _, _ in }
    var clipError: (String) -> Void = { _ in }
    let clipMonitor = ClipMonitor()
    let sampler = LiveSampler()
    let listening = Listening()
    let speaker = SpeakerMonitor()
    let reference = ReferenceDeck()
    private var clips: USBClips?
    // MIDI scans can unbind repeatedly when recording offline or over BLE.
    // Keep local audio until a wired LOOM takes over or we go to background.
    private var localAudio: USBClips?
    var sampleAudio: USBClips {
        if let audio = clips ?? localAudio { return audio }
        let audio = USBClips(monitor: clipMonitor, sampler: sampler, listening: listening, usb: false, send: { _ in }, report: clipError)
        audio.beforeAudio = { [weak self] in self?.speaker.stop() }
        localAudio = audio
        return audio
    }

    func updateVocalMonitor() { clips?.updateVocalMonitor() }

    func stopListening() {
        if listening.note != nil { (clips ?? localAudio)?.stopAudition() }
        listening.stop()
    }

    func stopSampleAudio() {
        let audio = clips ?? localAudio
        audio?.stopSample(interrupted: true)
        audio?.stopAudition()
    }
    private var probe: BluetoothProbe?
    private var probeTask: Task<Void, Never>?
    var received: ([UInt8]) -> Void = { _ in }
    var updating: () -> Bool = { false }
    var transferring: () -> Bool = { false }
    private var recheckWhenIdle = false
    var hasSavedUpdate: () -> Bool = { false }
    private var client: MIDIClientRef = 0
    private var input: MIDIPortRef = 0
    private var output: MIDIPortRef = 0
    private var source: MIDIEndpointRef = 0
    private var destination: MIDIEndpointRef = 0
    private var kind: Route?
    private var generation = 0
    private var active = false
    private let bluetoothMIDI = BluetoothMIDI()
    private var usingBluetoothPicker = false

    func start() {
        active = true
        reference.audio = { [weak self] in
            guard let self, !self.updating() else { return nil }
            return self.sampleAudio
        }
        reference.clock = { [weak self] in
            guard let self, self.kind == .usb(.loom), !self.updating() else { return nil }
            return ReferenceClock(port: self.output, destination: self.destination)
        }
        reference.send = { [weak self] bytes in
            guard let self, self.kind == .usb(.loom), !self.updating() else { return }
            try? self.sendUSB(bytes)
        }
        reference.active(true)
        bluetoothMIDI.refreshMIDI = { [weak self] in self?.scan() }
        bluetoothMIDI.report = { [weak self] in self?.report($0) }
        if client == 0 {
            let result = MIDIClientCreateWithBlock("Sketchbook" as CFString, &client) { [weak self] note in
                switch note.pointee.messageID {
                case .msgSetupChanged, .msgObjectAdded, .msgObjectRemoved, .msgPropertyChanged:
                    DispatchQueue.main.async { self?.scan() }
                default: break
                }
            }
            guard result == noErr else { changed("MIDI unavailable", nil, false); return }
        }
        scan()
    }

    func setBluetoothPickerOpen(_ open: Bool) {
        usingBluetoothPicker = open
        if open { bluetoothMIDI.setEnabled(false) }
        else { scan() }
    }

    func stop() {
        active = false
        reference.active(false)
        speaker.stop()
        localAudio?.disconnect()
        localAudio = nil
        bluetoothMIDI.setEnabled(false)
        unbind()
        changed(nil, nil, false)
    }

    private func unbind() {
        reference.setWired(false)
        generation += 1
        clips?.disconnect()
        clips = nil
        probeTask?.cancel()
        probeTask = nil
        probe = nil
        recheckWhenIdle = false
        if input != 0 {
            if source != 0 { MIDIPortDisconnectSource(input, source) }
            MIDIPortDispose(input)
        }
        input = 0
        source = 0
        destination = 0
        kind = nil
    }

    private func property(_ object: MIDIObjectRef, _ key: CFString) -> String {
        var value: Unmanaged<CFString>?
        guard MIDIObjectGetStringProperty(object, key, &value) == noErr, let value else { return "" }
        return value.takeRetainedValue() as String
    }

    func recheckPreferredLink() -> Bool {
        guard recheckWhenIdle, !transferring() else { return false }
        scan()
        return true
    }

    func scan(_ mode: FM1Discovery.Scan = .refresh) {
        guard active, client != 0 else { return }
        if output == 0, MIDIOutputPortCreate(client, "Recall" as CFString, &output) != noErr {
            changed("Couldn’t open MIDI output", nil, false)
            return
        }
        var wired = [(MIDIEndpointRef, MIDIEndpointRef, Route)]()
        var wireless = wired, candidates = wired
        var wirelessNames = [MIDIEndpointRef: String]()
        defer {
            bluetoothMIDI.setEnabled(!usingBluetoothPicker && !updating() &&
                                     wired.isEmpty && candidates.isEmpty && wireless.isEmpty)
        }
        var rejected = [String: Int]()
        let sources = MIDIGetNumberOfSources()
        var unpaired = 0, offline = 0, other = 0
        for i in 0..<sources {
            let endpoint = MIDIGetSource(i)
            var entity: MIDIEntityRef = 0, device: MIDIDeviceRef = 0
            guard MIDIEndpointGetEntity(endpoint, &entity) == noErr, entity != 0,
                  MIDIEntityGetDevice(entity, &device) == noErr, device != 0,
                  MIDIEntityGetNumberOfDestinations(entity) == 1 else { unpaired += 1; continue }
            let out = MIDIEntityGetDestination(entity, 0)
            guard out != 0 else { unpaired += 1; continue }
            guard ![device, entity, endpoint, out].contains(where: { object in
                var value: Int32 = 0
                return MIDIObjectGetIntegerProperty(object, kMIDIPropertyOffline, &value) == noErr && value != 0
            }) else { offline += 1; continue }
            let names = [property(device, kMIDIPropertyModel), property(device, kMIDIPropertyName),
                         property(entity, kMIDIPropertyName), property(endpoint, kMIDIPropertyName),
                         property(endpoint, kMIDIPropertyDisplayName), property(out, kMIDIPropertyDisplayName)]
            let label = names.joined(separator: " ")
            let driver = property(device, kMIDIPropertyDriverOwner)
            let vendor = property(device, kMIDIPropertyManufacturer)
            let keepProbe = endpoint == source && out == destination && kind == .usb(.probe)
            guard let route = FM1Discovery.route(names: label, driver: driver, manufacturer: vendor,
                                                 recovery: hasSavedUpdate() || keepProbe) else {
                let type = FM1Discovery.transport(names: label, driver: driver).rawValue
                rejected[type, default: 0] += 1
                other += 1; continue
            }
            if route == .bluetooth {
                wireless.append((endpoint, out, route))
                wirelessNames[endpoint] = FM1Discovery.bluetoothName(label)
            } else if route == .usb(.probe) { candidates.append((endpoint, out, route)) }
            else { wired.append((endpoint, out, route)) }
        }
        func isBound(_ pair: (MIDIEndpointRef, MIDIEndpointRef, Route)) -> Bool {
            guard pair.0 == source, pair.1 == destination else { return false }
            // Late USB labels must not tear down an already-proven transfer.
            if updating(), case .usb = kind, case .usb = pair.2 { return true }
            return pair.2 == kind
        }
        let excluded = rejected.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
        report("scan sources=\(sources) unpaired=\(unpaired) offline=\(offline) other=\(other)[\(excluded)] wired=\(wired.count) probe=\(candidates.count) bluetooth=\(wireless.count)")
        if mode == .restartDrivers {
            // Reading the CoreMIDI registry repeatedly cannot recover a USB
            // device missing from the registry itself. Never reset mid-stream.
            if updating(), wireless.isEmpty, unpaired == 0, other == 0, wired.count + candidates.count <= 1 {
                unbind()
                changed(nil, nil, false)
                MIDIPortDispose(output)
                output = 0
                report("driver rescan status=\(MIDIRestart())")
                // References from before MIDIRestart must not be used again.
                return
            }
            report("driver rescan skipped: other MIDI ports")
        }
        let confirmedBluetooth = kind == .bluetooth && probe == nil && wireless.contains(where: isBound)
        let matches: [(MIDIEndpointRef, MIDIEndpointRef, Route)]
        recheckWhenIdle = false
        switch FM1Discovery.select(hasWired: !wired.isEmpty, hasProbe: !candidates.isEmpty,
                                   confirmedBluetooth: confirmedBluetooth, transferring: transferring(),
                                   updating: updating()) {
        case .keepBluetooth(let recheck):
            recheckWhenIdle = recheck
            return
        case .wired: matches = wired
        case .probe: matches = candidates
        case .wireless: matches = wireless
        case .none: matches = []
        }
        guard matches.count == 1, let pair = matches.first else {
            unbind()
            changed(matches.isEmpty ? nil : "Connect just one FM‑1", nil, false)
            return
        }
        if isBound(pair) {
            guard mode == .reopen, case .usb = pair.2 else { return }
            report("reopening silent USB port")
        }
        unbind()
        changed(nil, nil, false)
        let token = generation
        let bluetoothName = wirelessNames[pair.0]
        // This endpoint belongs only to this binding. Its queue closes on
        // disconnect, even if an old CoreMIDI callback is still in flight.
        let playback = pair.2 == .usb(.loom) ? ClipPlayback(store: USBClips.recordings) : nil
        // Use CoreMIDI's MIDI 1.0 byte adapter for LOOM's existing SysEx protocol.
        let result = MIDIInputPortCreateWithBlock(client, "Capture" as CFString, &input) { [weak self] list, _ in
            for packet in list.unsafeSequence() {
                // CoreMIDI and AVAudioTime share the mach_absolute_time clock.
                // A zero timestamp means now, not when the main queue catches up.
                let now = mach_absolute_time()
                let stamp = packet.pointee.timeStamp
                let received = AVAudioTime.seconds(forHostTime: stamp > 0 && stamp <= now ? stamp : now)
                let bytes = Array(packet.bytes())
                playback?.receive(bytes, received: received)
                DispatchQueue.main.async {
                    guard let self, token == self.generation else { return }
                    if self.probe != nil {
                        if self.probe?.accept(bytes) == true {
                            if let bluetoothName { self.bluetoothMIDI.remember(bluetoothName) }
                            self.probe = nil
                            self.probeTask?.cancel()
                            self.probeTask = nil
                            self.changed(nil, nil, true)
                            self.scan()
                        }
                    } else {
                        self.clips?.receive(bytes, received: received)
                        self.received(bytes)
                    }
                }
            }
        }
        let status = result == noErr ? MIDIPortConnectSource(input, pair.0, nil) : result
        guard status == noErr else {
            report("input error \(status)")
            unbind()
            changed("Couldn’t open LOOM. Reconnect MIDI.", nil, false)
            return
        }
        (source, destination, kind) = pair
        if kind == .usb(.loom) {
            localAudio?.disconnect()
            localAudio = nil
            clips = USBClips(monitor: clipMonitor, sampler: sampler, listening: listening, usb: true, playback: playback, send: { [weak self] bytes in
                guard let self, self.generation == token, self.kind == .usb(.loom) else { return }
                try? self.sendUSB(bytes)
            }, report: clipError)
            clips?.beforeAudio = { [weak self] in self?.speaker.stop() }
            clips?.referenceRemote = { [weak self] in self?.reference.remote($0) }
            reference.setWired(true)
        }
        if case let .usb(port) = pair.2 { changed(nil, port, false); return }
        probe = BluetoothProbe()
        changed("Bluetooth paired · Checking LOOM…", nil, false)
        probeTask = Task { [weak self] in
            var attempts = 0
            while !Task.isCancelled {
                guard let self, self.generation == token, let probe = self.probe else { return }
                if attempts == 3 { self.changed("Bluetooth paired · LOOM not responding", nil, false) }
                try? self.send(probe.request)
                attempts += 1
                do { try await Task.sleep(for: .seconds(attempts < 3 ? 1 : 4)) } catch { return }
            }
        }
    }

    func sendUSB(_ bytes: [UInt8]) throws {
        guard case .usb = kind else { throw SketchError.interrupted }
        try send(bytes)
    }

    func send(_ bytes: [UInt8]) throws {
        let list = MIDIPacketList.Builder(byteSize: max(512, bytes.count + 64))
        guard destination != 0, list.append(timestamp: 0, data: bytes) != nil,
              list.withUnsafePointer({ MIDISend(output, destination, $0) }) == noErr else {
            throw SketchError.interrupted
        }
    }
}
#endif
