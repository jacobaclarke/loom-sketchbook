import Foundation

/// Standard FM-1 backup.c / fm1_backup.py, not the Sketchbook framing.
/// This is the only request we send in the system protocol: BU_REQ("LM8B").
struct ArchiveStream {
    static let request: [UInt8] = [0xf0,0x00,0x32,0x09,0x22,0x00,0x00,0x00,0x26,0x4d,0x70,0x08,0x62,0x0e,0xf7]
    private var bytes = Data()

    // The update protocol is a continuous little-endian bitstream, unlike
    // Sketchbook's groups of seven. Ignore traffic for other services.
    mutating func append(_ packet: [UInt8]) throws -> Data? {
        let wire = packet.dropFirst().dropLast()
        let unpacked = FM1Wire.unpack(wire)
        guard unpacked.count >= 3, unpacked.starts(with: [0, 0x59]), [0x42, 0x43].contains(unpacked[2]) else { return nil }
        guard unpacked.count >= 7, FM1Wire.pack(unpacked).elementsEqual(wire),
              unpacked[3] == unpacked.count - 7, unpacked[4] == 0, unpacked[5] == 0 else { throw SketchError.invalid }
        let payload = unpacked[6..<(unpacked.count - 1)]
        guard FM1Wire.checksum(payload) == unpacked.last else { throw SketchError.invalid }
        let body = Data(payload)
        if unpacked[2] == 0x42 {
            guard (5...132).contains(body.count), body.le(0) == bytes.count,
                  bytes.count + body.count - 4 <= 20 + 25 * (8 + 3840) else { throw SketchError.invalid }
            bytes.append(body.dropFirst(4))
            return nil
        }
        guard body.count == 10, body[8] == 0, body.le(0) == bytes.count,
              body.le(4) == Int(Project.checksum(bytes)) else { throw SketchError.invalid }
        return bytes
    }
}

/// Reassemble saved slots without ever loading one on the instrument. Preserve
/// the original archive as well: kits and modulation favorites have no Sketch type.
struct DeviceArchive {
    private(set) var items = [Sketch]()
    private(set) var unsupported = 0

    init(_ image: Data) throws {
        let objects = Array(1...24) + [26] // app.h APP_BACKUP_OBJS; never BLE keys
        guard image.count >= 20, image.starts(with: "LM8B".utf8),
              (3...4).contains(image.le(4, 2)), image.le(6, 2) == objects.count else { throw SketchError.incompatible }
        let end = image.count - 4
        guard Int(Project.checksum(image.prefix(12))) == image.le(12),
              Int(Project.checksum(image.prefix(end))) == image.le(end) else { throw SketchError.invalid }
        var parts = [Data](), offset = 16
        for id in objects {
            guard offset + 8 <= end, image.le(offset, 2) == id else { throw SketchError.invalid }
            let size = image.le(offset + 2, 2), crc = image.le(offset + 4)
            offset += 8
            guard size <= 3840, offset + size <= end else { throw SketchError.invalid }
            let data = image.subdata(in: offset..<(offset + size))
            guard Int(Project.checksum(data)) == crc else { throw SketchError.invalid }
            parts.append(data)
            offset += size
        }
        guard offset == end else { throw SketchError.invalid }
        for slot in 1...3 {
            let i = 1 + (slot - 1) * 7, settings = parts[i]
            guard !settings.isEmpty else { continue }
            guard settings.count >= 8 else { throw SketchError.invalid }
            guard [40, 168].contains(settings.le(4)) else { unsupported += 1; continue }
            var project = try Self.project(settings, streams: parts[(i+1)...(i+6)])
            project.name = "Project \(slot)"
            project.sourceSlot = slot
            items.append(project)
        }
        for bank in parts[22...23] where !bank.isEmpty {
            guard bank.count >= 4 else { throw SketchError.invalid }
            guard bank.le(0) == 21 else { unsupported += 1; continue }
            guard bank.count == 4 + 32 * 93 else { throw SketchError.invalid }
            for i in stride(from: 4, to: bank.count, by: 93) where bank[i] != 0 {
                let data = bank.prefix(4) + bank[i..<(i + 93)]
                items.append(try Sketch.captured(data, as: .preset))
            }
        }
        if !parts[24].isEmpty { try favorites(parts[24]) }
    }

    private static func project(_ settings: Data, streams: ArraySlice<Data>) throws -> Sketch {
        guard let first = streams.first, first.count >= 16, first.le(0) == 2 else { throw SketchError.invalid }
        let length = first.le(12), raw = first.le(4)
        guard (1...Project.patternLimit).contains(length), (1..<0x100000).contains(raw) else { throw SketchError.invalid }
        var packed = first.subdata(in: 16..<first.count)
        for chunk in streams.dropFirst() {
            if packed.count >= length { break } // unused sectors may have old data
            guard chunk.count > 4, chunk.le(0) == 2 else { throw SketchError.invalid }
            packed.append(chunk.dropFirst(4))
        }
        guard packed.count == length,
              Int(Project.checksum(try expand(packed, count: raw))) == first.le(8) else { throw SketchError.invalid }
        // Slots are tagged separately from the private, length-checked transfer envelope.
        // Normalize only after validating the untouched archive, objects and pattern stream.
        var wire = settings
        if settings.le(4) == 168 {
            guard raw == 72_140 else { throw SketchError.invalid }
            wire[4] = 40
        }
        return try Sketch.captured(Data(first[12..<16]) + packed + wire, as: .project)
    }

    private mutating func favorites(_ bank: Data) throws {
        guard bank.count >= 36, bank.starts(with: "LFB1".utf8) else { throw SketchError.invalid }
        var offset = 36
        for slot in 0..<16 {
            let length = bank.le(4 + 2 * slot, 2)
            if length == 0 { continue }
            guard length > 28, offset + length <= bank.count else { throw SketchError.invalid }
            let data = bank.subdata(in: offset..<(offset + length))
            offset += length
            guard data.starts(with: [76,70,65,86,1]), Sketch.favoriteHash(data.dropLast(4)) == data.le(length - 4)
            else { throw SketchError.invalid }
            if data[5] == 3 { continue } // modulation lane, kept in the archive
            let size = data.le(6, 2)
            guard (39...4096).contains(size) else { throw SketchError.invalid }
            var record = data.prefix(24) + (try Self.expand(data.subdata(in: 24..<(length - 4)), count: size - 28))
            let hash = Sketch.favoriteHash(record)
            for i in 0..<4 { record.append(UInt8(truncatingIfNeeded: hash >> (i * 8))) }
            items.append(try Sketch.captured(record, as: .sequence))
        }
        guard offset == bank.count else { throw SketchError.invalid }
    }

    // lz.c: bounded literals and overlapping 16-bit back references.
    private static func expand(_ data: Data, count: Int) throws -> Data {
        var result = [UInt8](), pos = 0
        result.reserveCapacity(count)
        while pos < data.count {
            let code = Int(data[pos]); pos += 1
            let n = (code & 127) + (code < 128 ? 1 : 3)
            guard result.count + n <= count else { throw SketchError.invalid }
            if code < 128 {
                guard pos + n <= data.count else { throw SketchError.invalid }
                result.append(contentsOf: data[pos..<(pos + n)])
                pos += n
            } else {
                guard pos + 2 <= data.count else { throw SketchError.invalid }
                let distance = data.le(pos, 2) + 1
                pos += 2
                guard distance <= result.count else { throw SketchError.invalid }
                for _ in 0..<n { result.append(result[result.count - distance]) }
            }
        }
        guard result.count == count else { throw SketchError.invalid }
        return Data(result)
    }
}
