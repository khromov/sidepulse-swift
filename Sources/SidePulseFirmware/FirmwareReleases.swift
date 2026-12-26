import CommonCrypto
import Foundation
import SidePulseCore

public enum FirmwareVersion {
    /// "v1.1" and "1.1.0" are the same release.
    static func normalize(_ value: String) throws -> String {
        string(try key(value))
    }

    static func string(_ key: [Int]) -> String { key.map(String.init).joined(separator: ".") }

    public static func key(_ value: String) throws -> [Int] {
        guard let match = value.wholeMatch(of: #/v?(\d+)\.(\d+)(?:\.(\d+))?/#.asciiOnlyDigits()),
              let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3 ?? "0") else {
            throw FirmwareError("Invalid firmware version: '\(value)'. Use a version such as 1.1.0.")
        }
        return [major, minor, patch]
    }
}

enum FirmwareChecksums {
    static func parse(_ data: Data) throws -> [String: String] {
        guard let text = String(data: data, encoding: .utf8) else { throw FirmwareError("Invalid firmware checksums.") }
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) where !line.allSatisfy(\.isWhitespace) {
            guard let match = line.wholeMatch(of: #/([0-9a-fA-F]{64})  ([A-Za-z0-9_.-]+)/#),
                  result[String(match.2)] == nil else {
                throw FirmwareError("Invalid firmware checksums.")
            }
            result[String(match.2)] = match.1.lowercased()
        }
        return result
    }

    static func verify(_ data: Data, _ expected: String?, name: String) throws {
        guard let expected, sha256(data) == expected else { throw FirmwareError("Firmware checksum mismatch: \(name).") }
    }

    static func sha256(_ data: Data) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG($0.count), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// What a firmware image is built for: a Dot's board revisions take different images under the same version.
public struct FirmwareTarget: Sendable, Hashable {
    public static let supportedRevisions = [2, 5]

    public var model: DeviceModel
    public var boardRevision: Int?

    public init(model: DeviceModel, boardRevision: Int? = nil) {
        self.model = model; self.boardRevision = boardRevision
    }

    public init(_ info: FirmwareInfo) {
        self.init(model: info.model, boardRevision: info.boardRevision)
    }

    public var name: String { FirmwarePresentation.name(model: model, boardRevision: boardRevision) }

    public func checkSupported() throws {
        guard model == .dot else { return }
        guard let boardRevision else {
            throw FirmwareError("Cannot verify the Dot's hardware revision, and the wrong firmware could break it. "
                + "Connect it directly over USB and try again.")
        }
        guard Self.supportedRevisions.contains(boardRevision) else {
            throw FirmwareError("Firmware updates are not supported for \(name).")
        }
    }

    /// The ZIP for this target among a release's checksums. An unsuffixed Dot ZIP counts only when it is one of the
    /// published ones known to be for revision 2.
    func packageName(release: String, checksums: [String: String]) throws -> String? {
        try checkSupported()
        let name = FirmwarePackage.fileName(target: self, version: release)
        if checksums[name] != nil { return name }
        guard model == .dot, boardRevision == 2 else { return nil }
        let legacy = FirmwarePackage.fileName(target: FirmwareTarget(model: .dot), version: release)
        guard let digest = checksums[legacy], digest == FirmwarePackage.legacyRev2Digests[release] else { return nil }
        return legacy
    }
}

public struct FirmwarePackage: Sendable, Equatable {
    static let maxBytes = 4 * 1024 * 1024
    static let files: Set<String> = [FirmwareWriter.fileName, "README.txt", "RELEASE_NOTES.txt", "SHA256SUMS.txt"]
    /// Published before Dot ZIPs named their revision.
    static let legacyRev2Digests = [
        "1.1.0": "0e7325cacfa08a30cced5d0250ab3032e4c4b2b615dc3a09acb99f6021627761",
        "1.1.14": "1d82c907dfb945f8714e9021afaf793a161eff13182967bcc5d63ebbc212cdb7",
        "1.1.17": "52897608decf9fec79e7f4a89affa4359df070a6d7f653cfa379ee3004a59130",
    ]

    public var target: FirmwareTarget
    public var version: String
    public var payload: Data

    static func fileName(target: FirmwareTarget, version: String) -> String {
        let revision = target.boardRevision.map { "-rev\($0)" } ?? ""
        return "sidepulse-\(target.model.rawValue)-\(version)\(revision)-ota.zip"
    }

    public func check(for target: FirmwareTarget) throws {
        try target.checkSupported()
        guard self.target == target else {
            throw FirmwareError("This firmware is for \(self.target.name), but the device is \(target.name).")
        }
    }

    /// False when the device already runs this version; throws for a downgrade.
    public func isUpgrade(from installed: String) throws -> Bool {
        guard let installedKey = try? FirmwareVersion.key(installed) else { return true }
        let offered = try FirmwareVersion.key(version)
        if installedKey == offered { return false }
        guard installedKey.lexicographicallyPrecedes(offered) else {
            throw FirmwareError("Firmware \(version) is older than installed version \(installed); downgrade refused.")
        }
        return true
    }

    /// Reads the device again first: a download can take a while, and a different card in the same slot must not
    /// get this image.
    public func transfer(to root: URL, expecting info: FirmwareInfo, willWrite: () -> Void = {}) throws {
        try check(for: FirmwareTarget(info))
        guard try FirmwareInfo.read(volume: root) == info else {
            throw FirmwareError("The connected device changed. Run the upgrade again.")
        }
        willWrite()
        try FirmwareWriter.write(payload, toVolume: root)
    }

    /// The model, version and revision come from the file name; the README and the package's own SHA256SUMS.txt
    /// must agree with it before the image is accepted.
    static func read(_ data: Data, fileName: String) throws -> FirmwarePackage {
        guard let match = fileName.wholeMatch(of: #/sidepulse-(dot|pro)-(\d+\.\d+\.\d+)(?:-rev([25]))?-ota\.zip/#.asciiOnlyDigits()),
              let model = DeviceModel(rawValue: String(match.1)), model == .dot || match.3 == nil else {
            throw FirmwareError("Use a customer OTA ZIP named sidepulse-dot-VERSION-revN-ota.zip or sidepulse-pro-VERSION-ota.zip.")
        }
        let version = String(match.2)
        guard data.count <= maxBytes else { throw FirmwareError("Firmware package exceeds the size limit.") }

        var contents: [String: Data] = [:]
        do {
            let archive = try ZipArchive(data)
            let names = archive.entries.map(\.name)
            let prefix = Set(names) == files ? "" : String(fileName.dropLast(".zip".count)) + "/"
            guard names.count == files.count, Set(names) == Set(files.map { prefix + $0 }) else {
                throw FirmwareError("Unexpected files in firmware package.")
            }
            guard archive.entries.reduce(0, { $0 + $1.size }) <= maxBytes else {
                throw FirmwareError("Expanded firmware package exceeds the size limit.")
            }
            for entry in archive.entries {
                contents[String(entry.name.dropFirst(prefix.count))] = try archive.contents(of: entry)
            }
        } catch let error as ZipArchive.Malformed {
            throw FirmwareError("Invalid firmware ZIP: \(error.message).")
        }

        let checksums = try FirmwareChecksums.parse(contents["SHA256SUMS.txt"] ?? Data())
        guard Set(checksums.keys) == files.subtracting(["SHA256SUMS.txt"]) else {
            throw FirmwareError("Firmware package checksums are incomplete.")
        }
        for (name, digest) in checksums.sorted(by: { $0.key < $1.key }) {
            try FirmwareChecksums.verify(contents[name] ?? Data(), digest, name: name)
        }
        let title = Data("\(model.productName) firmware update - version \(version)".utf8)
        let readme = (contents["README.txt"] ?? Data()).split(omittingEmptySubsequences: false) { $0 == 0x0A || $0 == 0x0D }
        guard readme.first.map({ Data($0) }) == title else {
            throw FirmwareError("Firmware package model or version does not match its filename.")
        }
        var target = FirmwareTarget(model: model)
        if let revision = match.3 {
            let notes = readme.map { String(decoding: $0, as: UTF8.self) }
                .filter { $0.lowercased().contains("hardware revision") }
            guard notes == ["For Dot hardware revision \(revision) only."] else {
                throw FirmwareError("The package's README does not confirm Dot hardware revision \(revision).")
            }
            target.boardRevision = Int(revision)
        } else if model == .dot {
            guard FirmwareChecksums.sha256(data) == legacyRev2Digests[version] else {
                throw FirmwareError("Cannot verify which Dot hardware revision this ZIP is for. Use a rev2 or rev5 package.")
            }
            target.boardRevision = 2
        }
        guard let payload = contents[FirmwareWriter.fileName], !payload.isEmpty else {
            throw FirmwareError("Firmware image is empty.")
        }
        return FirmwarePackage(target: target, version: version, payload: payload)
    }
}

/// Releases are the `firmware/vX.Y.Z` folders of the upstream repository, each with a SHA256SUMS.txt
/// covering its ZIPs.
public struct FirmwareReleases {
    static let listingURL = "https://api.github.com/repos/inteliwear/sidepulse/contents/firmware?ref=main"
    static let downloadRoot = "https://raw.githubusercontent.com/inteliwear/sidepulse/main/firmware"

    /// GETs a URL, failing once the body passes the byte limit.
    var download: (URL, Int) throws -> Data

    public init(download: @escaping (URL, Int) throws -> Data = { try HTTPDownload.fetch($0, limit: $1) }) {
        self.download = download
    }

    /// Newest first; a release without a ZIP for `target` is skipped, unless `version` asked for exactly that release.
    public func loadPackage(target: FirmwareTarget, version: String?, file: URL?) throws -> FirmwarePackage {
        try target.checkSupported()
        if let file {
            let package = try FirmwarePackage.read(try Self.readLocal(file), fileName: file.lastPathComponent)
            try package.check(for: target)
            return package
        }
        let releases = try version.map { [try FirmwareVersion.normalize($0)] } ?? publishedVersions()
        for release in releases {
            let checksums = try checksums(of: release)
            guard let name = try target.packageName(release: release, checksums: checksums) else { continue }
            let data = try fetch("\(Self.downloadRoot)/v\(release)/\(name)", limit: FirmwarePackage.maxBytes)
            try FirmwareChecksums.verify(data, checksums[name], name: name)
            let package = try FirmwarePackage.read(data, fileName: name)
            try package.check(for: target)
            return package
        }
        let requested = try version.map { " for \(try FirmwareVersion.normalize($0))" } ?? ""
        throw FirmwareError("No published \(target.name) firmware package found\(requested).")
    }

    /// The newest release for each target, without downloading any image. A failure keeps the answers found before it.
    func latestVersions(for targets: Set<FirmwareTarget>) -> (versions: [FirmwareTarget: String], failure: Error?) {
        var remaining = targets
        var latest: [FirmwareTarget: String] = [:]
        do {
            for release in try publishedVersions() where !remaining.isEmpty {
                let checksums = try checksums(of: release)
                for target in remaining where try target.packageName(release: release, checksums: checksums) != nil {
                    latest[target] = release
                    remaining.remove(target)
                }
            }
        } catch {
            return (latest, error)
        }
        return (latest, nil)
    }

    private func checksums(of release: String) throws -> [String: String] {
        try FirmwareChecksums.parse(try fetch("\(Self.downloadRoot)/v\(release)/SHA256SUMS.txt", limit: 65_536))
    }

    func publishedVersions() throws -> [String] {
        let data = try fetch(Self.listingURL, limit: 1024 * 1024)
        guard let entries = (try? JSONValue.parse(data))?.arrayValue else {
            throw FirmwareError("The firmware release listing is invalid.")
        }
        let keys = Set(entries.compactMap { entry -> [Int]? in
            guard entry["type"]?.stringValue == "dir", let name = entry["name"]?.stringValue,
                  name.wholeMatch(of: #/v\d+\.\d+\.\d+/#.asciiOnlyDigits()) != nil else { return nil }
            return try? FirmwareVersion.key(name)
        })
        guard !keys.isEmpty else { throw FirmwareError("No published firmware releases found.") }
        return keys.sorted { $1.lexicographicallyPrecedes($0) }.map(FirmwareVersion.string)
    }

    private func fetch(_ address: String, limit: Int) throws -> Data {
        guard let url = URL(string: address) else { throw FirmwareError("Invalid firmware URL: \(address)") }
        let data: Data
        do {
            data = try download(url, limit)
        } catch let error as FirmwareError {
            throw error
        } catch {
            var reason = ErrorText.describe(error)
            if reason.hasSuffix(".") { reason.removeLast() }
            throw FirmwareError("Could not download firmware release data: \(reason). "
                + "You can use --file with a local OTA ZIP.")
        }
        guard data.count <= limit else { throw FirmwareError("Firmware download exceeds the size limit.") }
        return data
    }

    private static func readLocal(_ file: URL) throws -> Data {
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            return try handle.read(upToCount: FirmwarePackage.maxBytes + 1) ?? Data()
        } catch {
            throw FirmwareError("Could not read \(file.path): \(ErrorText.describe(error))")
        }
    }
}
