import Foundation

public enum BackupProgress: Equatable {
    case savedSlots, samples(Int), working, waiting, complete(added: Int, unsupported: Int), failed(SketchError)
    case samplesIncomplete
}

/// One read-only pass per connection. Never mixes a restore or preset write
/// into discovery. The caller serializes these reads with Sketchbook jobs.
final class ConnectionBackup {
    private let library: Library
    private let current: () -> [Sketch]
    private let persist: (Sketch) throws -> Void
    private var archive = ArchiveStream()
    private var bank = Data()
    private var size = SampleBank.header
    private var added = 0, unsupported = 0
    private var samplesIncomplete = false
    var state: BackupProgress = .savedSlots

    init(library: Library, current: @escaping () -> [Sketch], persist: @escaping (Sketch) throws -> Void) {
        self.library = library
        self.current = current
        self.persist = persist
    }

    private func store(_ items: [Sketch]) throws {
        let existing = current()
        var known = Set(existing.filter { $0.backup == nil }.map(\.backupKey))
        for item in items {
            if let slot = item.sourceSlot {
                // Keep identical projects in different numbered slots discoverable.
                if existing.contains(where: { $0.sourceSlot == slot && $0.backupKey == item.backupKey }) { continue }
            } else if !known.insert(item.backupKey).inserted { continue }
            do { try persist(item) } catch { throw SketchError.storage }
            added += 1
        }
    }

    func storeWorking(_ item: Sketch) throws {
        var item = item
        item.name = "Working project"
        try store([item])
        state = samplesIncomplete ? .samplesIncomplete : .complete(added: added, unsupported: unsupported)
    }

    // A missing or damaged bank should never cost the unsaved working project.
    func skipSamples() {
        samplesIncomplete = true
        state = .working
    }

    // LSMP includes a CRC over the bank body. The complete header also covers
    // every name, flag and slice count. A deletion invalidates the fast path.
    private struct SampleReceipt: Codable {
        let header: Data, saved: Set<UUID>
    }
    private var receipt: URL { library.folder.appendingPathComponent("user-samples.plist") }
    private var bankCount: Int { min(Frame.chunk, size - bank.count) }
    private static let readBank = Frame.prefix + [17, 0] // SMP_READ, bank 0
    private var readRequest: [UInt8] {
        Self.readBank + Frame.encode(bank.count) + Frame.encode(bankCount, width: 2) + [0xf7]
    }

    func expects(_ packet: [UInt8]) -> Bool {
        switch state {
        case .savedSlots:
            let header = FM1Wire.unpack(packet.dropFirst().dropLast().prefix(4))
            return header == [0, 0x59, 0x42] || header == [0, 0x59, 0x43]
        case .samples: return packet.starts(with: Self.readBank)
        default: return false
        }
    }

    /// The archive is pushed. Sample reads instead have one request in flight.
    /// Returning nil means wait for the next archive frame, or start the working
    /// project pull if state changed to .working.
    func accept(_ packet: [UInt8]) throws -> [UInt8]? {
        if state == .savedSlots {
            guard let image = try archive.append(packet) else { return nil }
            let saved = try DeviceArchive(image)
            do { try library.writeArchive(image) } catch { throw SketchError.storage }
            try store(saved.items)
            unsupported = saved.unsupported
            state = .samples(0)
            return readRequest
        }
        guard case .samples = state, packet.starts(with: Self.readBank) else { return nil }
        guard packet.count >= 11, Frame.number(packet[6..<9]) == bank.count else { throw SketchError.invalid }
        guard packet[9] == 0 else { throw SketchError.busy }
        bank.append(try Frame.unpack(packet[10..<(packet.count - 1)], count: bankCount))
        if bank.count == SampleBank.header {
            guard !bank.allSatisfy({ $0 == 0xff }) else { state = .working; return nil }
            guard bank.starts(with: [76,83,77,80,3,0]), bank[6] <= 46,
                  [SampleBank.capacity, SampleBank.capacity + 16384].contains(bank.le(16)) else { throw SketchError.incompatible }
            size += bank.le(8)
            guard size <= SampleBank.capacity else { throw SketchError.invalid }
            let hasUserAudio = (0..<Int(bank[6])).contains { bank[64 + $0 * SampleBank.entry + 33] & 3 == 0 }
            if !hasUserAudio { state = .working; return nil }
            if let data = try? Data(contentsOf: receipt),
               let previous = try? PropertyListDecoder().decode(SampleReceipt.self, from: data),
               previous.header == bank, !previous.saved.isEmpty,
               previous.saved.isSubset(of: Set(current().filter { $0.kind == .sample }.map(\.id))) {
                state = .working
                return nil
            }
        }
        if bank.count < size {
            if size > SampleBank.header { state = .samples(100 * bank.count / size) }
            return readRequest
        }
        let items = try SampleBank.samples(bank, userOnly: true)
        try store(items)
        let keys = Set(items.map(\.project))
        let saved = Set(current().filter { $0.kind == .sample && keys.contains($0.project) }.map(\.id))
        let cache = SampleReceipt(header: bank.prefix(SampleBank.header), saved: saved)
        // A missing cache costs an extra read, not a lost backup.
        try? PropertyListEncoder().encode(cache).write(to: receipt, options: .atomic)
        state = .working
        return nil
    }
}
