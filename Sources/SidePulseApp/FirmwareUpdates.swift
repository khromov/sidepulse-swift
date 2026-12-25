import AppKit
import SidePulseCore
import SidePulseFirmware

/// Offers newer firmware for the connected devices and installs it once the user confirms.
@MainActor
final class FirmwareUpdates {
    private(set) var states: [String: FirmwareUpdateState] = [:]
    var onChange: (() -> Void)?

    private let runtime: SidePulseRuntime
    private var checking = false
    private var checkedDevices: [String: FirmwareInfo] = [:]
    /// A device's own results outlive checks until it restarts with other firmware.
    private var results: [String: (info: FirmwareInfo, state: FirmwareUpdateState)] = [:]
    private var installing: String?

    /// Downloads block, and the checker remembers its last answer, so both stay on this queue.
    private let queue = DispatchQueue(label: "io.sidepulse.firmware-updates", qos: .utility)
    private nonisolated let checker = CheckerBox()

    private final class CheckerBox: @unchecked Sendable {
        let checker = FirmwareUpdateChecker()
    }

    private nonisolated static let restartTime: TimeInterval = 10

    init(runtime: SidePulseRuntime) {
        self.runtime = runtime
    }

    /// Runs on every runtime update; the checker decides when to ask GitHub again.
    func refresh() {
        var devices: [String: FirmwareInfo] = [:]
        for device in runtime.deviceInfos() where device.connected { devices[device.id] = device.firmware }
        results = results.filter { devices[$0.key] == nil || devices[$0.key] == $0.value.info }
        guard !devices.isEmpty else {
            publish([:])
            return
        }
        guard !checking, installing == nil else { return }
        checking = true
        checkedDevices = devices
        queue.async { [checker] in
            let states = checker.checker.states(for: devices)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.checking = false
                    self.publish(states)
                }
            }
        }
    }

    private func publish(_ checked: [String: FirmwareUpdateState]) {
        let new = checked.merging(results.mapValues(\.state)) { $1 }
        guard new != states else { return }
        states = new
        onChange?()
    }

    func confirmAndInstall(deviceID: String) {
        guard installing == nil, case .available(let version)? = states[deviceID],
              let device = runtime.deviceInfos().first(where: { $0.id == deviceID && $0.connected }),
              let info = device.firmware, info == checkedDevices[deviceID] else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = FirmwarePresentation.confirmTitle(device: FirmwareTarget(info).name, version: version)
        alert.informativeText = FirmwarePresentation.confirmMessage
        alert.addButton(withTitle: FirmwarePresentation.upgradeButton)
        alert.addButton(withTitle: FirmwarePresentation.cancelButton)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        installing = deviceID
        set(.installing(version: version), for: deviceID, info: info)
        DiagnosticsLog.shared.log("firmware: installing \(version) on \(device.name) (\(device.root.path))")
        let leds = runtime.leds
        queue.async {
            let result = Result {
                let package = try FirmwareReleases().loadPackage(target: FirmwareTarget(info), version: version, file: nil)
                guard try package.isUpgrade(from: info.version) else {
                    throw FirmwareError("This firmware is no longer newer than the installed version.")
                }
                guard leds.hold(deviceID: deviceID) else {
                    throw FirmwareError("An LED update of this device has not finished. Try again in a moment.")
                }
                try package.transfer(to: device.root, expecting: info)
            }
            leds.releaseHold(deviceID: deviceID, after: Self.restartTime)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.finish(result, version: version, device: device, info: info) }
            }
        }
    }

    private func finish(_ result: Result<Void, Error>, version: String, device: DeviceInfo, info: FirmwareInfo) {
        installing = nil
        switch result {
        case .success:
            DiagnosticsLog.shared.log("firmware: sent \(version) to \(device.name) (\(device.root.path))")
            set(.transferred(version: version), for: device.id, info: info)
            AppServices.showAlert(title: "Firmware sent", message: FirmwarePresentation.transferredMessage(version: version))
        case .failure(let error):
            let message = ErrorText.describe(error)
            DiagnosticsLog.shared.log("firmware: upgrade of \(device.name) failed: \(message)")
            results[device.id] = nil
            states[device.id] = .available(version: version)
            onChange?()
            AppServices.showAlert(title: "Firmware upgrade failed", message: message, style: .warning)
        }
    }

    private func set(_ state: FirmwareUpdateState, for deviceID: String, info: FirmwareInfo) {
        results[deviceID] = (info, state)
        states[deviceID] = state
        onChange?()
    }
}
