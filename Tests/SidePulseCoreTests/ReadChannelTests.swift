import Foundation
import XCTest
@testable import SidePulseCore

/// Decodes the sectors read, as the Pro's firmware does, and answers with its status.
final class FakeCard {
    var id: UInt32 = 0, total = 0, received = 0, state: UInt8 = 0, error: UInt8 = 0, destination: UInt8 = 0
    var symbols: UInt32 = 0, capacity: UInt32 = 164_864
    var storage: (saved: UInt8, active: UInt8)? = (0, 0)
    private(set) var payload = Data()
    private(set) var frames = 0
    private(set) var pauses: [TimeInterval] = []
    /// Symbols that another reader of the file adds before the next ones.
    var foreignSymbols: [UInt8] = []
    var lostFrames = 0
    var tornStatuses = 0
    var corruptPayloadCRC = false
    var rejects = false
    private var stream: [UInt8] = []
    private var time = 0.0

    var channel: ReadChannel {
        ReadChannel(path: "/Volumes/SidePulse/setup.html", clock: { self.time },
                    pause: { self.pauses.append($0); self.time += $0 }, readSector: read)
    }

    private func read(_ sector: Int) -> Data {
        time += 0.0005
        guard sector != ReadChannel.statusSector else { return status() }
        take(UInt8(sector))
        while let extra = foreignSymbols.popLast() { take(extra) }
        return Data(count: 512)
    }

    private func take(_ symbol: UInt8) {
        symbols &+= 1
        stream.append(symbol)
        if stream.suffix(6) == [16, 16, 1, 2, 3, 4] { stream = [] }
        guard stream.suffix(6) == [17, 17, 4, 3, 2, 1] else { return }
        let nibbles = Array(stream.dropLast(6))
        stream = []
        guard nibbles.count % 2 == 0, nibbles.allSatisfy({ $0 < 16 }) else { return }
        let packet = Data(stride(from: 0, to: nibbles.count, by: 2).map { nibbles[$0] << 4 | nibbles[$0 + 1] })
        guard packet.count > 18, ReadChannel.crc16(packet.dropLast(2)) == UInt16(packet[packet.count - 2]) << 8 | UInt16(packet[packet.count - 1]) else { return }
        if lostFrames > 0 { lostFrames -= 1; return }
        accept(packet)
    }

    private func accept(_ packet: Data) {
        func number(_ at: Int, _ count: Int) -> Int { packet[at..<at + count].reduce(0) { $0 << 8 | Int($1) } }
        frames += 1
        let name = String(decoding: packet[6..<6 + Int(packet[5])], as: UTF8.self), start = 6 + name.utf8.count
        let offset = number(start + 4, 4), chunk = packet[(start + 10)..<(packet.count - 2)]
        if UInt32(number(1, 4)) != id { payload = Data() }
        id = UInt32(number(1, 4)); total = number(start, 4)
        XCTAssertEqual(number(start + 8, 2), chunk.count)
        if offset == payload.count { payload += chunk }
        received = payload.count
        destination = ["LEDS.LED": 0, "FIRMWARE.BIN": 2, "STORAGE.CFG": 3][name] ?? 1
        state = received == total ? 3 : 1
        if rejects { state = 4; error = 7 }
        if destination == 3, state == 3 { storage?.saved = payload == Data("readonly".utf8) ? 1 : 0 }
    }

    private func status() -> Data {
        var raw = [UInt8](repeating: 0, count: 64)
        func put(_ value: UInt32, at: Int, _ count: Int = 4) {
            for index in 0..<count { raw[at + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(count - 1 - index))) }
        }
        raw.replaceSubrange(0..<8, with: Array("READ2ME1".utf8))
        raw[8] = 1; raw[9] = state; raw[10] = error; raw[11] = destination
        put(id, at: 12); put(UInt32(total), at: 16); put(UInt32(received), at: 20); put(symbols, at: 32); put(capacity, at: 40)
        put(UInt32(ReadChannel.crc16(payload) ^ (corruptPayloadCRC ? 1 : 0)), at: 44, 2)
        if let storage { raw[58] = 1; raw[59] = storage.saved; raw[60] = storage.active }
        put(UInt32(ReadChannel.crc16(Data(raw[..<62]))), at: 62, 2)
        if tornStatuses > 0 { tornStatuses -= 1; raw[20] ^= 1 }
        return Self.sector(raw)
    }

    static func sector(_ raw: [UInt8]) -> Data {
        var sector = Data(repeating: 0x20, count: 256)
        sector += Data(("<!--READ2ME1:" + raw.map { String(format: "%02x", $0) }.joined() + "-->\n").utf8)
        return sector + Data(repeating: 0x20, count: 512 - sector.count)
    }
}

final class ReadChannelTests: XCTestCase {
    /// From the Python project's tests/fixtures/read2me-vectors.txt.
    private static let symbols = "101001020304000100010002000300040008040c040504040503020e040c040504040000000000000003000000000000000000000003060f060606060909090e111104030201"
    private static let status = "52454144324d4531010300000102030400000003000000030000000100000000000000460000000000028400d62a0001e240000026940000001a000000000848"
    private static let page = "202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020203c212d2d52454144324d45313a35323435343134343332346434353331303130333030303030313032303330343030303030303033303030303030303330303030303030313030303030303030303030303030343630303030303030303030303238343030643632613030303165323430303030303236393430303030303031613030303030303030303834382d2d3e0a20202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020202020200a"

    private func bytes(_ hex: String) -> [UInt8] {
        let digits = Array(hex)
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! }
    }

    // MARK: Format

    func testMatchesThePythonVectors() throws {
        XCTAssertEqual(ReadChannel.crc16(Data("123456789".utf8)), 0x29B1)
        XCTAssertEqual(ReadChannel.frame(transferID: 0x0102_0304, destination: .leds, total: 3, offset: 0, chunk: Data("off".utf8)),
                       bytes(Self.symbols))
        let status = try XCTUnwrap(ReadChannel.Status(sector: Data(bytes(Self.page))))
        XCTAssertEqual(status.transferID, 0x0102_0304)
        XCTAssertEqual(status.payloadCRC, ReadChannel.crc16(Data("off".utf8)))
        XCTAssertEqual([status.total, status.received], [3, 3])
        XCTAssertEqual(status.state, .done)
        XCTAssertNil(status.storage)
    }

    func testDamagedStatusesAreRefused() {
        func sector(_ change: (inout [UInt8]) -> Void, sealed: Bool = true) -> Data {
            var raw = bytes(Self.status)
            change(&raw)
            if sealed {
                let crc = ReadChannel.crc16(Data(raw[..<62]))
                raw[62] = UInt8(crc >> 8); raw[63] = UInt8(crc & 255)
            }
            return FakeCard.sector(raw)
        }
        XCTAssertNotNil(ReadChannel.Status(sector: sector({ _ in })))
        XCTAssertNil(ReadChannel.Status(sector: sector({ $0[20] ^= 1 }, sealed: false)), "torn")
        for offset in [0, 8, 9, 10, 11] {
            XCTAssertNil(ReadChannel.Status(sector: sector({ $0[offset] = 255 })), "byte \(offset)")
        }
        for offset in [256, 269, 300, 397] {
            var page = Data(bytes(Self.page))
            page[offset] = 255
            XCTAssertNil(ReadChannel.Status(sector: page), "page byte \(offset)")
        }
        XCTAssertNil(ReadChannel.Status(sector: Data()))
        XCTAssertNil(ReadChannel.Status(sector: Data(count: 512)))
        XCTAssertEqual(ReadChannel.Status(sector: sector({ $0[58] = 1; $0[60] = 1 }))?.storage,
                       StorageStatus(saved: .on, active: .readonly))
        XCTAssertNil(ReadChannel.Status(sector: sector({ $0[58] = 1; $0[59] = 2 })))
    }

    // MARK: Sending

    func testSendsAProgramAndReturnsItsID() throws {
        let card = FakeCard()
        card.id = 7
        card.tornStatuses = 3
        let id = try card.channel.send(Data("off".utf8), to: .leds)
        XCTAssertEqual(card.payload, Data("off".utf8))
        XCTAssertEqual(card.id, id)
        XCTAssertNotEqual(id, 7)
        XCTAssertFalse(card.pauses.contains(ReadChannel.restartQuiet))
    }

    func testALostFrameIsSentAgain() throws {
        let card = FakeCard()
        card.lostFrames = 2
        _ = try card.channel.send(Data("#FF0000".utf8), to: .leds)
        XCTAssertEqual(card.payload, Data("#FF0000".utf8))
        card.lostFrames = 100
        XCTAssertThrowsError(try card.channel.send(Data("off".utf8), to: .leds))
    }

    func testWaitsOutAnotherReaderBeforeSending() throws {
        let card = FakeCard()
        card.foreignSymbols = [5]
        _ = try card.channel.send(Data("off".utf8), to: .leds)
        XCTAssertEqual(card.payload, Data("off".utf8))
    }

    func testUnconfirmedTransfersFail() {
        for spoil in [{ $0.rejects = true }, { $0.corruptPayloadCRC = true }, { $0.capacity = 2 }, { $0.capacity = 0 }, { $0.state = 2 }] as [(FakeCard) -> Void] {
            let card = FakeCard()
            spoil(card)
            XCTAssertThrowsError(try card.channel.send(Data("off".utf8), to: .leds))
        }
    }

    func testAFileThatNeverReachesTheDeviceIsReported() {
        let page = Data(bytes(Self.page))
        var time = 0.0
        let channel = ReadChannel(path: "/x/setup.html", clock: { time }, pause: { time += $0 }, readSector: { _ in time += 0.001; return page })
        XCTAssertThrowsError(try channel.send(Data("off".utf8), to: .leds)) {
            XCTAssertEqual($0.localizedDescription, "Reads of /x/setup.html do not reach the device, so it cannot be controlled this way")
        }
    }

    func testFirmwareGoesInChunksAndTheDeviceIsLeftAloneToRestart() throws {
        let image = Data((0..<1500).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let card = FakeCard()
        card.lostFrames = 1
        _ = try card.channel.send(image, to: .firmware)
        XCTAssertEqual(card.payload, image)
        XCTAssertEqual(card.frames, 3)
        XCTAssertEqual(card.pauses.last, ReadChannel.restartQuiet)

        let broken = FakeCard()
        broken.corruptPayloadCRC = true
        XCTAssertThrowsError(try broken.channel.send(image, to: .firmware))
        XCTAssertEqual(broken.pauses.last, ReadChannel.restartQuiet, "it may restart anyway")
    }

    func testStorageModeIsSaved() throws {
        let card = FakeCard()
        _ = try card.channel.send(Data("readonly".utf8), to: .storage)
        XCTAssertEqual(try card.channel.status().storage, StorageStatus(saved: .readonly, active: .on))
    }

    // MARK: Files

    func testOnlyOneProcessAtATimeUsesTheControlFile() throws {
        let volume = FileManager.default.temporaryDirectory.appendingPathComponent("sp-channel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: volume) }
        let file = ReadChannel.file(onVolume: volume)
        XCTAssertFalse(ReadChannel.isPresent(onVolume: volume))
        try Data(count: 100).write(to: file)
        XCTAssertFalse(ReadChannel.isPresent(onVolume: volume), "a different setup.html")
        XCTAssertThrowsError(try ReadChannel.open(volume: volume) { _ in })
        try Data(count: 9728).write(to: file)
        XCTAssertTrue(ReadChannel.isPresent(onVolume: volume))
        try UncachedFile.reading(file) { first in
            XCTAssertTrue(try first.lock(timeout: 0))
            try UncachedFile.reading(file) { XCTAssertFalse(try $0.lock(timeout: 0.05)) }
        }
        try UncachedFile.reading(file) { XCTAssertTrue(try $0.lock(timeout: 0)) }
    }

    func testTheTransportFollowsTheFirmware() throws {
        for (version, channel, readOnly) in [("1.0.5", false, false), ("unknown", false, false), ("1.1.0-rc.1", false, false),
                                             ("1.0.5-read2me.13", false, false), ("", false, false), ("1", false, false),
                                             ("1.1", true, false), ("1.1.0", true, false), ("v1.1.1+build", true, false),
                                             ("1.1.17", true, false), ("1.1.18-rc.1", true, false), ("1.1.18", true, true),
                                             ("1.10.0", true, true), ("2.0", true, true)] {
            let info = FirmwareInfo(model: .pro, version: version, serial: "SPP-1")
            XCTAssertEqual(info.supportsReadChannel, channel, version)
            XCTAssertEqual(info.supportsReadOnlyCard, readOnly, version)
            XCTAssertFalse(FirmwareInfo(model: .dot, version: version, serial: "SPD-1").supportsReadChannel)
        }
    }

    /// Regression: a second old Pro was never pointed out once the first one's upgrade had started.
    func testEachOldProIsPointedOutOnceItsUpdateCheckHasAnAnswer() {
        func pro(_ name: String, _ version: String) -> DeviceInfo {
            let root = URL(fileURLWithPath: "/x/\(name)")
            return DeviceInfo(id: name, name: name, root: root, target: root, connected: true, display: .agent, brightness: 255,
                              ledCount: 8, firmware: FirmwareInfo(model: .pro, version: version, serial: name))
        }
        let devices = [pro("a", "1.0.5"), pro("b", "1.1.17"), pro("c", "1.1.18")]
        var checked = ["a": devices[0].firmware!]
        var updates: [String: FirmwareUpdateState] = ["a": .available(version: "1.1.18")]
        var warnings = OldFirmwareWarnings()
        func next() -> String? { warnings.next(devices: devices, checked: checked, updates: updates, wantsReadOnly: true)?.device.id }
        XCTAssertEqual(next(), "a")
        XCTAssertNil(next(), "b has not been checked yet")
        checked["b"] = devices[1].firmware
        updates["b"] = .installing(version: "1.1.18")
        XCTAssertNil(next())
        updates["b"] = .failed(message: "offline")
        XCTAssertEqual(next(), "b")
        XCTAssertNil(next())
    }

    func testWarningsSayWhatToUpdate() {
        func warning(_ version: String, _ model: DeviceModel = .pro, readOnly: Bool = true) -> String? {
            FirmwarePresentation.readOnlyWarning(FirmwareInfo(model: model, version: version, serial: "S"), wantsReadOnly: readOnly)
        }
        XCTAssertEqual(warning("1.1.17"), "Firmware 1.1.17 cannot make the card read-only. Update it to 1.1.18 or newer.")
        XCTAssertNil(warning("1.1.17", readOnly: false))
        XCTAssertNil(warning("1.1.18"))
        XCTAssertNil(warning("1.0.5", .dot))
        XCTAssertEqual(warning("1.0.5", readOnly: false)?.hasPrefix("Firmware 1.0.5 is too old for read-only LED control"), true)
        XCTAssertEqual(warning("unknown")?.hasPrefix("Its firmware is too old"), true)
        XCTAssertEqual(FirmwarePresentation.storageLabel(StorageStatus(saved: .readonly, active: .on)), "Card becomes read-only when reinserted")
        XCTAssertEqual(FirmwarePresentation.storageLabel(StorageStatus(saved: .readonly, active: .readonly)), "Card is read-only")
    }
}
