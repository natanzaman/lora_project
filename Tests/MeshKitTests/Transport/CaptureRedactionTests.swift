import Foundation
import MeshProto
import XCTest

@testable import MeshKit

final class CaptureRedactionTests: XCTestCase {
    private func bytes(_ m: FromRadio) throws -> Data { try m.serializedData() }

    private func adminPacket(_ admin: AdminMessage) throws -> MeshPacket {
        var data = DataMessage()
        data.portnum = .adminApp
        data.payload = try admin.serializedData()
        var packet = MeshPacket()
        packet.decoded = data
        return packet
    }

    private func contains(_ haystack: Data, _ needle: Data) -> Bool {
        haystack.range(of: needle) != nil
    }

    func testChannelPskIsZeroedKeepingItsLength() throws {
        let raw = try bytes(Fixtures.channel(psk: Fixtures.crewPsk))
        let redacted = try XCTUnwrap(CaptureRedaction.fromRadio(raw))
        XCTAssertFalse(contains(redacted, Fixtures.crewPsk))
        let channel = try FromRadio(serializedBytes: redacted).channel
        XCTAssertEqual(channel.settings.psk, Data(count: 32))
        XCTAssertEqual(channel.settings.name, "crew")
    }

    func testPublicPskSettingsAndSecretFreeFramesAreKeptByteExact() throws {
        XCTAssertNil(CaptureRedaction.fromRadio(try bytes(Fixtures.channel(psk: Data([1])))))
        XCTAssertNil(CaptureRedaction.fromRadio(try bytes(Fixtures.channel(psk: Data()))))
        XCTAssertNil(CaptureRedaction.fromRadio(try bytes(Fixtures.loraConfig())))
        XCTAssertNil(CaptureRedaction.fromRadio(try bytes(Fixtures.bluetoothConfig())))
        XCTAssertNil(CaptureRedaction.fromRadio(Data([0xFF, 0xFF])))
    }

    func testBluetoothPinAndPrivateKeyAreZeroed() throws {
        var bt = Config.BluetoothConfig()
        bt.enabled = true
        bt.fixedPin = 482_913
        var c = Config()
        c.bluetooth = bt
        var m = FromRadio()
        m.config = c
        let pin = try XCTUnwrap(CaptureRedaction.fromRadio(try bytes(m)))
        XCTAssertEqual(try FromRadio(serializedBytes: pin).config.bluetooth.fixedPin, 0)
        XCTAssertTrue(try FromRadio(serializedBytes: pin).config.bluetooth.enabled)

        let secret = Data((0..<32).map { UInt8(0xC0 | ($0 & 0x0F)) })
        var sec = Config.SecurityConfig()
        sec.privateKey = secret
        sec.publicKey = Data(repeating: 7, count: 32)
        c.security = sec
        m.config = c
        let key = try XCTUnwrap(CaptureRedaction.fromRadio(try bytes(m)))
        XCTAssertFalse(contains(key, secret))
        XCTAssertEqual(try FromRadio(serializedBytes: key).config.security.publicKey, Data(repeating: 7, count: 32))
    }

    func testAdminChannelInBothDirectionsIsRedacted() throws {
        var channel = Channel()
        channel.index = 1
        var settings = ChannelSettings()
        settings.psk = Fixtures.crewPsk
        channel.settings = settings

        var response = AdminMessage()
        response.getChannelResponse = channel
        var from = FromRadio()
        from.packet = try adminPacket(response)
        let redactedFrom = try XCTUnwrap(CaptureRedaction.fromRadio(try from.serializedData()))
        XCTAssertFalse(contains(redactedFrom, Fixtures.crewPsk))

        var set = AdminMessage()
        set.setChannel = channel
        var to = ToRadio()
        to.packet = try adminPacket(set)
        let redactedTo = try XCTUnwrap(CaptureRedaction.toRadio(try to.serializedData()))
        XCTAssertFalse(contains(redactedTo, Fixtures.crewPsk))
        let admin = try AdminMessage(serializedBytes: try ToRadio(serializedBytes: redactedTo).packet.decoded.payload)
        XCTAssertEqual(admin.setChannel.settings.psk, Data(count: 32))
    }

    /// A recorded handshake must not hold the crew key, while live traffic is untouched.
    func testRecordedHandshakeHoldsNoCrewKey() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meshkit-redact-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let mock = MockTransport()
        let rec = RecordingTransport(wrapping: mock, directory: dir)
        var live: [Data] = []
        let stream = rec.events
        let collector = Task { () -> [Data] in
            var out: [Data] = []
            for await event in stream {
                if case .fromRadio(let d) = event { out.append(d) }
                if out.count == 3 { break }
            }
            return out
        }
        try await rec.connect()
        for frame in Fixtures.channelSlots(count: 2) + [Fixtures.loraConfig()] {
            mock.emitRaw(try frame.serializedData())
        }
        live = await collector.value
        XCTAssertTrue(live.contains { contains($0, Fixtures.crewPsk) }, "live traffic must keep the key")

        let ok = await eventually {
            ((try? RecordingTransport.readCapture(directory: dir))?.filter { $0.dir == .from }.count ?? 0) >= 3
        }
        XCTAssertTrue(ok)
        let capture = try RecordingTransport.readCapture(directory: dir)
        let fromEntries = capture.filter { $0.dir == .from }
        XCTAssertEqual(fromEntries.map(\.note), ["redacted", nil, nil])
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            let data = try Data(contentsOf: dir.appendingPathComponent(name))
            XCTAssertFalse(contains(data, Fixtures.crewPsk), "\(name) holds the crew key")
        }
    }
}
