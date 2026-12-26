import Foundation
import SidePulseCore

/// One upgrade as the app runs it: it finds and checks the image before touching the device, and pauses the
/// device's other writes only as long as needed.
public struct FirmwareInstall {
    /// How long a device takes to apply an image and restart.
    static let restartTime: TimeInterval = 10

    var releases: FirmwareReleases
    /// Stops other writes to the device; false when one would not finish.
    var hold: () -> Bool
    /// Ends the hold after a delay.
    var release: (TimeInterval) -> Void

    public init(releases: FirmwareReleases = FirmwareReleases(), hold: @escaping () -> Bool,
                release: @escaping (TimeInterval) -> Void) {
        self.releases = releases; self.hold = hold; self.release = release
    }

    public func run(version: String, on root: URL, info: FirmwareInfo) throws {
        let package = try releases.loadPackage(target: FirmwareTarget(info), version: version, file: nil)
        guard try package.isUpgrade(from: info.version) else {
            throw FirmwareError("This firmware is no longer newer than the installed version.")
        }
        var pause: TimeInterval = 0
        defer { release(pause) }
        guard hold() else {
            throw FirmwareError("An LED update of this device has not finished. Try again in a moment.")
        }
        // A transfer that fails partway may still make the device restart.
        try package.transfer(to: root, expecting: info) { pause = Self.restartTime }
    }
}

/// What the app last did to each device. It outranks the update check until the device reports other firmware or
/// has had time to restart, so an upgrade that did not take is offered again.
public struct FirmwareInstallResults {
    static let restartWindow: TimeInterval = 60

    private var entries: [String: (info: FirmwareInfo, state: FirmwareUpdateState, until: TimeInterval)] = [:]

    public init() {}

    public mutating func record(_ state: FirmwareUpdateState, for deviceID: String, info: FirmwareInfo, now: TimeInterval) {
        if case .transferred = state {
            entries[deviceID] = (info, state, now + Self.restartWindow)
        } else {
            entries[deviceID] = (info, state, .infinity)
        }
    }

    public mutating func remove(_ deviceID: String) { entries[deviceID] = nil }

    /// `devices` holds what each connected device reports.
    public mutating func expire(devices: [String: FirmwareInfo], now: TimeInterval) {
        entries = entries.filter { id, entry in now < entry.until && (devices[id] == nil || devices[id] == entry.info) }
    }

    public func states(over checked: [String: FirmwareUpdateState]) -> [String: FirmwareUpdateState] {
        checked.merging(entries.mapValues(\.state)) { $1 }
    }
}
