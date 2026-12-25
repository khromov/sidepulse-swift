import Darwin
import Foundation

/// The device firmware generates `STATUS.TXT` afresh on every read of it.
public enum DeviceStatusFile {
    public static let fileName = "STATUS.TXT"
    public static let keepaliveReadLimit = 4096
    public static let statusReadLimit = 65_536
    static let blockSize = 512

    public static func url(forVolume root: URL) -> URL {
        root.appendingPathComponent(fileName, isDirectory: false)
    }

    /// Reads past the page cache so every read reaches the card: a cached read neither keeps an SD
    /// reader awake nor shows firmware installed since the volume was mounted.
    public static func read(_ url: URL, limit: Int = keepaliveReadLimit) throws -> Data {
        guard let fd = try LedWriter.openRegularFile(url.path, flags: O_RDONLY) else {
            errno = ENOENT
            throw FileUtil.posixError("Could not open \(url.path)")
        }
        defer { close(fd) }
        guard fcntl(fd, F_NOCACHE, 1) != -1, fcntl(fd, F_RDAHEAD, 0) != -1 else {
            throw FileUtil.posixError("Could not bypass the cache for \(url.path)")
        }
        try invalidateCache(fd, path: url.path)

        // Despite F_NOCACHE, a read into an unaligned buffer goes through the cache.
        var allocated: UnsafeMutableRawPointer?
        let failure = posix_memalign(&allocated, Int(getpagesize()), Int(getpagesize()))
        guard failure == 0, let buffer = allocated else {
            errno = failure
            throw FileUtil.posixError("Could not read \(url.path)")
        }
        defer { free(buffer) }

        var data = Data()
        while data.count < limit {
            let count = pread(fd, buffer, blockSize, off_t(data.count))
            if count < 0 {
                if errno == EINTR { continue }
                throw FileUtil.posixError("Could not read \(url.path)")
            }
            data.append(buffer.assumingMemoryBound(to: UInt8.self), count: count)
            if count < blockSize { break }
        }
        return data
    }

    /// F_NOCACHE does not evict pages that an earlier cached read (Finder, `cat`) left behind.
    private static func invalidateCache(_ fd: Int32, path: String) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw FileUtil.posixError("Could not read \(path)") }
        let size = Int(info.st_size)
        guard size > 0 else { return }
        guard let mapping = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), mapping != MAP_FAILED else {
            throw FileUtil.posixError("Could not map \(path)")
        }
        defer { munmap(mapping, size) }
        // The mapping is never touched, which would read the pages back in.
        guard msync(mapping, size, MS_INVALIDATE) == 0 else {
            throw FileUtil.posixError("Could not drop the cached copy of \(path)")
        }
    }
}

public enum DeviceModel: String, Sendable, Equatable, CaseIterable {
    case dot, pro

    public var productName: String { self == .dot ? "SidePulse Dot" : "SidePulse Pro" }
}

public struct FirmwareError: Error, LocalizedError, Equatable {
    public var message: String

    public init(_ message: String) { self.message = message }

    public var errorDescription: String? { message }
}

/// The model and firmware a device reports in `STATUS.TXT`.
public struct FirmwareInfo: Sendable, Equatable {
    public static let unknownVersion = "unknown"
    static let unassignedSerial = "unassigned"

    public var model: DeviceModel
    public var version: String
    public var serial: String
    /// Only for a Dot, whose revisions need different firmware; nil when it could not be verified.
    public var boardRevision: Int?

    public init(model: DeviceModel, version: String, serial: String, boardRevision: Int? = nil) {
        self.model = model; self.version = version; self.serial = serial; self.boardRevision = boardRevision
    }

    /// Nil when the text names neither model or both; an older Pro that reports no release
    /// version gets `unknownVersion`.
    public init?(statusText data: Data) {
        guard let status = Self.parse(data) else { return nil }
        self = status.info
        boardRevision = Self.agreed(status.revisions)
    }

    /// `revisions` holds what the text says about a Dot's board, and is nil when it says something unreadable.
    private static func parse(_ data: Data) -> (info: FirmwareInfo, revisions: Set<Int>?)? {
        var fields: [String: String] = [:]
        var revisionFields: [String] = []
        let text = String(decoding: data.filter { $0 != 0 }, as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let gap = trimmed.firstIndex(where: \.isWhitespace) ?? trimmed.endIndex
            let name = String(trimmed[..<gap]), value = trimmed[gap...].trimmingCharacters(in: .whitespaces)
            if name == "board_revision" || name == "board_rev" {
                revisionFields.append(value)
            } else if !value.isEmpty {
                fields[name] = value
            }
        }
        let dot = fields["app_version"] != nil || (fields["app_build"] != nil && fields["fw_state"] != nil)
        let pro = fields["release_version"] != nil || (fields["firmware_version"] != nil && fields["firmware_slot"] != nil)
        guard dot != pro else { return nil }
        let info = FirmwareInfo(model: dot ? .dot : .pro,
                                version: fields[dot ? "app_version" : "release_version"] ?? unknownVersion,
                                serial: fields["serial"] ?? unassignedSerial)
        guard dot else { return (info, []) }

        var revisions = Set<Int>()
        if let field = revisionFields.first {
            guard revisionFields.count == 1, (1...3).contains(field.utf8.count), let revision = UInt(field) else {
                return (info, nil)
            }
            revisions.insert(Int(revision))
        }
        if knownRev2Builds.contains([info.version, fields["app_git"] ?? "", fields["app_build"] ?? ""]) { revisions.insert(2) }
        return (info, revisions)
    }

    /// Sources that disagree identify nothing.
    private static func agreed(_ revisions: Set<Int>?) -> Int? {
        revisions?.count == 1 ? revisions?.first : nil
    }

    /// Dots released before `STATUS.TXT` or USB named the board, as version, commit and build time.
    private static let knownRev2Builds: Set<[String]> = [
        ["1.0.0", "0f4011cb5d35", "2026-08-05T22:44:12Z"],
        ["1.0.2", "6378ab999ab0", "2026-08-05T23:25:42Z"],
        ["1.0.4", "bedb63ebd0bf", "2026-08-19T20:08:39Z"],
        ["1.0.5", "8ec26860bc91", "2026-09-29T07:59:01Z"],
        ["1.1.0", "8b0b76875ef9", "2026-09-29T17:40:50Z"],
        ["1.1.14", "1e20afc0965f", "2026-09-30T17:27:03Z"],
        ["1.1.17", "8fe3e5b3f168", "2026-11-22T20:18:07Z"],
    ]

    public static func read(volume root: URL) throws -> FirmwareInfo {
        try read(volume: root, askUSB: DotUSB.info(forVolume:))
    }

    static func read(volume root: URL, askUSB: (URL) throws -> DotUSB.Info?) throws -> FirmwareInfo {
        let file = DeviceStatusFile.url(forVolume: root)
        let data = try DeviceStatusFile.read(file, limit: DeviceStatusFile.statusReadLimit)
        guard var (info, revisions) = parse(data) else {
            throw FirmwareError("Cannot identify a SidePulse Dot or Pro from \(file.path).")
        }
        guard info.model == .dot, revisions != nil else { return info }
        do {
            if let usb = try askUSB(root) {
                let same = usb.serial == info.serial && usb.version == info.version && usb.storageActive
                if same { revisions?.insert(usb.boardRevision) } else { revisions = nil }
            }
        } catch {
            revisions = nil
        }
        info.boardRevision = agreed(revisions)
        return info
    }
}

public enum FirmwareWriter {
    public static let fileName = "FIRMWARE.BIN"

    /// Unlike a LEDS.LED write, a failed sync fails the transfer, because the device applies the image
    /// once it has landed.
    public static func write(_ payload: Data, toVolume root: URL) throws {
        let target = root.appendingPathComponent(fileName, isDirectory: false)
        let isNew = !FileManager.default.fileExists(atPath: target.path)
        guard let fd = try LedWriter.openRegularFile(target.path, flags: O_WRONLY | O_CREAT) else {
            throw FirmwareError("Could not open \(target.path)")
        }
        guard ftruncate(fd, 0) == 0, FileUtil.writeAll(fd, payload), fsync(fd) == 0 else {
            let failure = FileUtil.posixError("Could not write \(target.path)")
            close(fd)
            throw transferFailure(failure)
        }
        if close(fd) != 0 && errno != EINTR {
            throw transferFailure(FileUtil.posixError("Could not write \(target.path)"))
        }
        if isNew {
            let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if directory >= 0 {
                _ = fsync(directory)
                close(directory)
            }
        }
    }

    private static func transferFailure(_ error: NSError) -> FirmwareError {
        FirmwareError("Firmware transfer did not finish: \(error.localizedDescription). Keep the device connected "
            + "for at least 10 seconds, then reconnect it and check its version before retrying.")
    }
}
