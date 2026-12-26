import Foundation

/// Only a single LOOM USB input/output pair can carry the phone return.
/// Port names alone are not enough to detect a cable or route change mid-take.
public struct PhoneReturn: Equatable, Sendable {
    public struct Port: Sendable {
        public let id: String
        public init?(usb: Bool, name: String, id: String) {
            guard usb, !id.isEmpty,
                  name.range(of: #"\bloom\b"#, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
            self.id = id
        }
    }

    public let inputID: String
    private let outputID: String
    public init?(inputs: [Port?], outputs: [Port?], channels: Int) {
        guard inputs.count == 1, outputs.count == 1, let input = inputs[0], let output = outputs[0],
              channels >= 2 else { return nil }
        inputID = input.id
        outputID = output.id
    }
}

/// USB-only Reference capture. The FM-1 drops the override after 1 s; stop
/// sooner if we lose its replies. Date each ACK by the request, not receipt,
/// so delayed MIDI or a stalled UI can't extend our view of the lease.
public struct PhoneCaptureLease: Sendable {
    public static let release = ReferenceRemote.header + [10, 0, 0xf7]
    private var token: UInt8
    private let started: TimeInterval
    private var sent: TimeInterval?
    private var confirmed: TimeInterval?

    public init(now: TimeInterval, token: UInt8) {
        precondition((1...127).contains(token))
        self.token = token
        started = now
    }

    public func expired(at now: TimeInterval) -> Bool {
        now - (confirmed ?? started) >= 0.75
    }

    public func ready(at now: TimeInterval) -> Bool {
        confirmed != nil && !expired(at: now)
    }

    public mutating func request(at now: TimeInterval) -> [UInt8]? {
        guard !expired(at: now) else { return nil }
        if let sent {
            guard now - sent >= 0.20 else { return nil }
            token = token == 127 ? 1 : token + 1
        }
        sent = now
        return ReferenceRemote.header + [10, token, 0xf7]
    }

    public mutating func acknowledge(_ reply: UInt8, at now: TimeInterval) {
        guard reply == token, let sent, !expired(at: now) else { return }
        confirmed = sent
    }
}

public struct ReferenceMeter: Sendable {
    public static let limit: TimeInterval = 1200
    public private(set) var seconds: TimeInterval = 0
    public private(set) var level: Float = 0
    public private(set) var heardAudio = false
    public init() {}

    public mutating func update(seconds: TimeInterval, leftDB: Float, rightDB: Float) {
        self.seconds = seconds
        let peak = max(leftDB.isFinite ? leftDB : -160, rightDB.isFinite ? rightDB : -160)
        level = min(1, max(0, (peak + 60) / 60))
        if peak > -72 { heardAudio = true }
    }
}
