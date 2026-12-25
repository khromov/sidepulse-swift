import Foundation
import SidePulseCore

/// Remembers the published versions, so polling it often asks GitHub only every few hours. Not thread-safe.
public final class FirmwareUpdateChecker {
    static let successInterval: TimeInterval = 6 * 3600
    static let failureInterval: TimeInterval = 300

    private let releases: FirmwareReleases
    private let clock: () -> TimeInterval
    private var latest: [FirmwareTarget: String] = [:]
    private var failure: String?
    private var checked: Set<FirmwareTarget> = []
    private var nextCheck: TimeInterval = 0

    public init(releases: FirmwareReleases = FirmwareReleases(),
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.releases = releases
        self.clock = clock
    }

    public func states(for devices: [String: FirmwareInfo]) -> [String: FirmwareUpdateState] {
        let targets = Set(devices.values.map(FirmwareTarget.init).filter { (try? $0.checkSupported()) != nil })
        if !targets.isEmpty, !targets.isSubset(of: checked) || clock() >= nextCheck {
            do {
                latest = try releases.latestVersions(for: targets)
                failure = nil
            } catch {
                // A failed check must never call a device up to date.
                latest = [:]
                failure = ErrorText.describe(error)
            }
            checked = targets
            nextCheck = clock() + (failure == nil ? Self.successInterval : Self.failureInterval)
        }
        return devices.mapValues(state)
    }

    private func state(_ info: FirmwareInfo) -> FirmwareUpdateState {
        let target = FirmwareTarget(info)
        do {
            try target.checkSupported()
            if let failure { return .failed(message: failure) }
            guard let version = latest[target] else { return .failed(message: "No release is available for \(target.name).") }
            // An unreadable or newer installed version is not offered an image from here.
            let installed = try FirmwareVersion.key(info.version)
            return installed.lexicographicallyPrecedes(try FirmwareVersion.key(version)) ? .available(version: version) : .upToDate
        } catch {
            return .failed(message: ErrorText.describe(error))
        }
    }
}
