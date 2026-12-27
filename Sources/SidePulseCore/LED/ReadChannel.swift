import Darwin
import Foundation

/// READ2ME v1, ported from Python's `_vendor/read2me.py`: the Pro's firmware watches which sectors of `setup.html`
/// are read, so data reaches it without macOS writing to the card. The firmware saves an LED program into its own
/// `LEDS.LED`, which macOS shows only after a remount.
public final class ReadChannel {
    public static let fileName = "setup.html"
    static let sectorSize = 512
    static let sectorCount = 19
    static let statusSector = 18
    static let chunkSize = 512

    private static let start: [UInt8] = [16, 16, 1, 2, 3, 4]
    private static let stop: [UInt8] = [17, 17, 4, 3, 2, 1]
    private static let probe = start + [16]
    private static let sendAttempts = 4
    private static let probeAttempts = 5
    /// The device restarts by itself after a firmware image, and any read meanwhile could disturb that.
    static let restartQuiet: TimeInterval = 5

    enum Destination: UInt8 {
        case leds = 0, firmware = 2, storage = 3

        var fileName: String {
            switch self {
            case .leds: DeviceDiscovery.fileName
            case .firmware: FirmwareWriter.fileName
            case .storage: "STORAGE.CFG"
            }
        }

        var ackTimeout: TimeInterval { self == .firmware ? 2 : 0.5 }
        var completionTimeout: TimeInterval { self == .firmware ? 30 : 5 }
    }

    private struct Interference: Error {}

    /// Another SidePulse process is sending.
    struct Busy: LocalizedError {
        var path: String
        var errorDescription: String? { "Another SidePulse process is using \(path)" }
    }

    private let path: String
    private let readSector: (Int) throws -> Data
    private let clock: () -> TimeInterval
    private let pause: (TimeInterval) -> Void

    init(path: String, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         pause: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
         readSector: @escaping (Int) throws -> Data) {
        self.path = path; self.clock = clock; self.pause = pause; self.readSector = readSector
    }

    static func file(onVolume root: URL) -> URL {
        root.appendingPathComponent(fileName, isDirectory: false)
    }

    static func isPresent(onVolume root: URL) -> Bool {
        var info = stat()
        return lstat(file(onVolume: root).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
            && info.st_size == sectorCount * sectorSize
    }

    /// Locks `setup.html` because a second sender, such as `sidepulse write` next to the app, garbles both.
    static func open<T>(volume root: URL, lockTimeout: TimeInterval = 5, _ body: (ReadChannel) throws -> T) throws -> T {
        let url = file(onVolume: root)
        return try UncachedFile.reading(url) { file in
            guard file.size == sectorCount * sectorSize else {
                throw LedError.writeFailed("\(url.path) is not the device's control file")
            }
            guard try file.lock(timeout: lockTimeout) else { throw Busy(path: url.path) }
            return try body(ReadChannel(path: url.path) { sector in
                try file.dropCache()
                return try file.readBlock(at: sector * sectorSize)
            })
        }
    }

    // MARK: Sending

    /// Returns the transfer's ID, which the device reports until its next transfer or restart.
    func send(_ payload: Data, to destination: Destination) throws -> UInt32 {
        let initial = try status()
        guard initial.state != .validating else { throw LedError.writeFailed("The device is busy with another transfer") }
        guard payload.count > 0, payload.count <= initial.capacity else {
            throw LedError.writeFailed("The device cannot take \(payload.count) bytes")
        }
        try waitUntilUndisturbed()

        var id = UInt32.random(in: 1...UInt32.max)
        while id == initial.transferID { id = UInt32.random(in: 1...UInt32.max) }
        func matches(_ status: Status) -> Bool {
            status.transferID == id && status.destination == destination.rawValue && status.total == payload.count
        }
        var status = initial
        var sentLastFrame = false
        defer { if sentLastFrame, destination == .firmware { pause(Self.restartQuiet) } }
        for offset in stride(from: 0, to: payload.count, by: Self.chunkSize) {
            let end = min(offset + Self.chunkSize, payload.count)
            let symbols = Self.frame(transferID: id, destination: destination, total: payload.count, offset: offset,
                                     chunk: payload.dropFirst(offset).prefix(Self.chunkSize))
            sentLastFrame = end == payload.count
            for attempt in 1...Self.sendAttempts {
                for symbol in symbols { _ = try readSector(Int(symbol)) }
                status = try poll(for: destination.ackTimeout) { matches($0) && $0.received >= end }
                if matches(status), status.received >= end { break }
                guard attempt < Self.sendAttempts else {
                    throw LedError.writeFailed("The device did not take \(destination.fileName) sent through \(path)")
                }
            }
        }
        if status.state == .validating {
            status = try poll(for: destination.completionTimeout) { $0.state != .validating }
        }
        guard matches(status), status.received == payload.count, status.state == .done, status.error == 0, status.payloadCRC == Self.crc16(payload) else {
            throw LedError.writeFailed("The device did not confirm \(destination.fileName) sent through \(path) "
                + "(state \(status.state), error \(status.error))")
        }
        return id
    }

    /// Another reader of `setup.html` (Finder, a preview) adds symbols of its own, usually only for a moment.
    private func waitUntilUndisturbed() throws {
        for attempt in 1...Self.probeAttempts {
            do {
                return try probeOnce()
            } catch is Interference {
                guard attempt < Self.probeAttempts else { break }
                pause(0.1)
            }
        }
        throw LedError.writeFailed("Another program is reading \(path), so the device cannot be reached")
    }

    /// Checks that each read reaches the device exactly once; a START alone cannot commit anything.
    private func probeOnce() throws {
        let before = try status()
        for symbol in Self.probe { _ = try readSector(Int(symbol)) }
        let expected = UInt32(Self.probe.count)
        let after = try poll(for: 1) { $0.symbols &- before.symbols >= expected }
        let seen = after.symbols &- before.symbols
        if seen > expected { throw Interference() }
        guard seen == expected else {
            throw LedError.writeFailed("Reads of \(path) do not reach the device, so it cannot be controlled this way")
        }
    }

    private func poll(for timeout: TimeInterval, until done: (Status) -> Bool) throws -> Status {
        let deadline = clock() + timeout
        while true {
            let status = try status()
            if done(status) || clock() >= deadline { return status }
            pause(0.01)
        }
    }

    /// A status read while the device updates it fails its checksum, so it is read again.
    func status() throws -> Status {
        for _ in 0..<10 {
            if let status = Status(sector: try readSector(Self.statusSector)) { return status }
            pause(0.01)
        }
        throw LedError.writeFailed("\(path) holds no device status")
    }

    // MARK: Format

    static func frame(transferID: UInt32, destination: Destination, total: Int, offset: Int, chunk: Data) -> [UInt8] {
        let name = Data(destination.fileName.utf8)
        var packet = Data([1]) + bigEndian(transferID) + Data([UInt8(name.count)]) + name
        packet += bigEndian(UInt32(total)) + bigEndian(UInt32(offset)) + bigEndian(UInt16(chunk.count)) + chunk
        packet += bigEndian(crc16(packet))
        return start + packet.flatMap { [$0 >> 4, $0 & 15] } + stop
    }

    private static func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    /// CRC-16/CCITT-FALSE.
    static func crc16(_ data: Data) -> UInt16 {
        data.reduce(0xFFFF) { crc, byte in
            (0..<8).reduce(crc ^ UInt16(byte) << 8) { value, _ in value & 0x8000 != 0 ? value << 1 ^ 0x1021 : value << 1 }
        }
    }

    enum State: UInt8 {
        case idle, receiving, validating, done, error
    }

    struct Status: Equatable {
        /// The ID of the LED program the device last took this way.
        var program: UInt32? { state == .done && destination == Destination.leds.rawValue ? transferID : nil }

        var state: State
        var error: UInt8
        var destination: UInt8
        var transferID: UInt32
        var total: Int
        var received: Int
        var symbols: UInt32
        /// The largest transfer the device takes.
        var capacity: Int
        var payloadCRC: UInt16
        /// Nil on firmware that cannot switch its storage mode.
        var storage: StorageStatus?

        private static let prefix = Data("<!--READ2ME1:".utf8), suffix = Data("-->\n".utf8)
        private static let hexLength = 128

        /// Nil for anything but an intact status.
        init?(sector: Data) {
            let sector = Data(sector)
            let hex = 256 + Self.prefix.count, end = hex + Self.hexLength
            guard sector.count == ReadChannel.sectorSize, sector[256..<hex] == Self.prefix,
                  sector[end..<end + Self.suffix.count] == Self.suffix,
                  let raw = Self.bytes(hex: sector[hex..<end]), raw.starts(with: Data("READ2ME1".utf8)), raw[8] == 1 else { return nil }
            func number(_ offset: Int, _ count: Int) -> UInt32 {
                raw[offset..<offset + count].reduce(0) { $0 << 8 | UInt32($1) }
            }
            guard number(62, 2) == UInt32(ReadChannel.crc16(Data(raw[..<62]))), let state = State(rawValue: raw[9]),
                  raw[10] <= 8, raw[11] <= 3 else { return nil }
            self.state = state
            error = raw[10]
            destination = raw[11]
            transferID = number(12, 4)
            total = Int(number(16, 4))
            received = Int(number(20, 4))
            symbols = number(32, 4)
            capacity = Int(number(40, 4))
            payloadCRC = UInt16(number(44, 2))
            guard raw[58] == 1 else { return }
            guard raw[59] <= 1, raw[60] <= 1 else { return nil }
            storage = StorageStatus(saved: raw[59] == 1 ? .readonly : .on, active: raw[60] == 1 ? .readonly : .on)
        }

        private static func bytes(hex: Data) -> [UInt8]? {
            func digit(_ byte: UInt8) -> UInt8? {
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
                case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
                default: nil
                }
            }
            let digits = hex.compactMap(digit)
            guard digits.count == hex.count else { return nil }
            return stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] }
        }
    }
}

public enum StorageMode: String, Sendable, Equatable {
    case on, readonly
}

/// `active` applies until the card is reinserted, `saved` from then on.
public struct StorageStatus: Sendable, Equatable {
    public var saved: StorageMode
    public var active: StorageMode

    public init(saved: StorageMode, active: StorageMode) { self.saved = saved; self.active = active }
}
