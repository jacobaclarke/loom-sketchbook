import XCTest
import SketchCore

final class PhoneReturnTests: XCTestCase {
    private let input = PhoneReturn.Port(usb: true, name: "LOOM-8", id: "in")
    private let output = PhoneReturn.Port(usb: true, name: "Loom FM-1", id: "out")

    func testStereoAndMultichannelLoomOnly() throws {
        let stereo = try XCTUnwrap(PhoneReturn(inputs: [input], outputs: [output], channels: 2))
        XCTAssertEqual(stereo, PhoneReturn(inputs: [input], outputs: [output], channels: 10))
        XCTAssertNil(PhoneReturn(inputs: [input], outputs: [output], channels: 1))
        XCTAssertNil(PhoneReturn(inputs: [], outputs: [output], channels: 2))
        XCTAssertNil(PhoneReturn(inputs: [input], outputs: [], channels: 2))
        let mic = PhoneReturn.Port(usb: false, name: "LOOM", id: "mic")
        let other = PhoneReturn.Port(usb: true, name: "Bloom", id: "b")
        for invalid in [mic, other, PhoneReturn.Port(usb: true, name: "LOOM", id: "")] {
            XCTAssertNil(PhoneReturn(inputs: [invalid], outputs: [output], channels: 2))
            XCTAssertNil(PhoneReturn(inputs: [input], outputs: [invalid], channels: 2))
            XCTAssertNil(PhoneReturn(inputs: [input, invalid], outputs: [output], channels: 2))
            XCTAssertNil(PhoneReturn(inputs: [input], outputs: [output, invalid], channels: 2))
        }
    }

    func testDeviceSwapInvalidatesEitherSide() throws {
        let pair = try XCTUnwrap(PhoneReturn(inputs: [input], outputs: [output], channels: 10))
        let replacement = PhoneReturn.Port(usb: true, name: "LOOM-8", id: "replacement")
        XCTAssertNotEqual(pair, PhoneReturn(inputs: [replacement], outputs: [output], channels: 10))
        XCTAssertNotEqual(pair, PhoneReturn(inputs: [input], outputs: [replacement], channels: 10))
    }

    func testAutomaticCaptureNeedsFreshMatchingAcknowledgements() throws {
        var lease = PhoneCaptureLease(now: 0, token: 127)
        let lr: [UInt8] = [0xf0, 0x7d, 0x4c, 0x52, 1]
        XCTAssertEqual(lease.request(at: 0), lr + [10, 127, 0xf7])
        XCTAssertNil(lease.request(at: 0.1))
        XCTAssertNil(ReferenceRemote(lr + [10, 127, 0xf7])) // don't accept our own request
        XCTAssertNil(ReferenceRemote(lr + [11, 0, 0xf7]))
        XCTAssertNil(ReferenceRemote(lr + [11, 128, 0xf7]))
        XCTAssertNil(ReferenceRemote(lr + [11, 127, 1, 0xf7]))
        lease.acknowledge(1, at: 0.02)
        XCTAssertFalse(lease.ready(at: 0.02))
        let reply = try XCTUnwrap(ReferenceRemote(lr + [11, 127, 0xf7]))
        guard case .captureAck(let token) = reply else { return XCTFail("capture reply") }
        lease.acknowledge(token, at: 0.03)
        XCTAssertTrue(lease.ready(at: 0.03))
        XCTAssertEqual(lease.request(at: 0.25), lr + [10, 1, 0xf7])
        lease.acknowledge(1, at: 0.30)
        XCTAssertTrue(lease.ready(at: 0.8))
        lease.acknowledge(1, at: 0.94) // duplicate cannot extend the lease
        XCTAssertTrue(lease.expired(at: 1.0))
        XCTAssertFalse(lease.ready(at: 1.0))
        XCTAssertNil(lease.request(at: 1.0))
        XCTAssertEqual(PhoneCaptureLease.release, lr + [10, 0, 0xf7])
    }

    func testOlderFirmwareAndStaleRepliesDoNotOpenRecorder() {
        var lease = PhoneCaptureLease(now: 10, token: 4)
        for n in 0...2 {
            let t = 10 + Double(n) / 4
            XCTAssertNotNil(lease.request(at: t))
            lease.acknowledge(UInt8(3 + n), at: t + 0.01)
            XCTAssertFalse(lease.ready(at: t + 0.01))
        }
        lease.acknowledge(6, at: 10.76)
        XCTAssertTrue(lease.expired(at: 10.76))
        XCTAssertFalse(lease.ready(at: 10.76))
    }

    func testMeterRejectsSilenceButRemembersEitherChannelThroughARest() {
        for channel in [0, 1] {
            var meter = ReferenceMeter()
            meter.update(seconds: 1, leftDB: -.infinity, rightDB: .nan)
            XCTAssertFalse(meter.heardAudio)
            XCTAssertEqual(meter.level, 0)
            meter.update(seconds: 2, leftDB: channel == 0 ? -12 : -160, rightDB: channel == 1 ? -12 : -160)
            XCTAssertTrue(meter.heardAudio)
            XCTAssertEqual(meter.level, 0.8, accuracy: 0.001)
            meter.update(seconds: ReferenceMeter.limit, leftDB: -160, rightDB: -160)
            XCTAssertEqual(meter.seconds, 1200)
            XCTAssertEqual(meter.level, 0)
            XCTAssertTrue(meter.heardAudio)
        }
    }
}
