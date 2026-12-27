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
    private var results = FirmwareInstallResults()
    private var installing: String?
    /// Devices whose old firmware was already pointed out since the app started.
    private var warned: Set<String> = []
    private var warning = false

    /// Downloads block, and the checker remembers its last answer, so both stay on this queue.
    private let queue = DispatchQueue(label: "io.sidepulse.firmware-updates", qos: .utility)
    private nonisolated let checker = CheckerBox()

    private final class CheckerBox: @unchecked Sendable {
        let checker = FirmwareUpdateChecker()
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(runtime: SidePulseRuntime) {
        self.runtime = runtime
    }

    /// Runs on every runtime update; the checker decides when to ask GitHub again.
    func refresh() {
        var devices: [String: FirmwareInfo] = [:]
        for device in runtime.deviceInfos() where device.connected { devices[device.id] = device.firmware }
        results.expire(devices: devices, now: now)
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
                    self.warnAboutOldFirmware()
                }
            }
        }
    }

    private func publish(_ checked: [String: FirmwareUpdateState]) {
        let new = results.states(over: checked)
        guard new != states else { return }
        states = new
        onChange?()
    }

    /// Waits for GitHub's first answer, so that the warning can offer the upgrade right away.
    private func warnAboutOldFirmware() {
        guard !warning, installing == nil else { return }
        let wantsReadOnly = runtime.settings.proReadOnly
        for device in runtime.deviceInfos() where device.connected && !warned.contains(device.id) {
            guard let info = device.firmware,
                  let text = FirmwarePresentation.readOnlyWarning(info, wantsReadOnly: wantsReadOnly) else { continue }
            warned.insert(device.id)
            warning = true
            defer { warning = false }
            if case .available? = states[device.id] {
                confirmAndInstall(deviceID: device.id, warning: text)
            } else {
                AppServices.showAlert(title: FirmwarePresentation.updateNeededTitle,
                                      message: text + "\n\n" + FirmwarePresentation.updateUnavailable, style: .warning)
            }
        }
    }

    /// With `warning`, the same question also says why the upgrade is needed.
    func confirmAndInstall(deviceID: String, warning: String? = nil) {
        guard installing == nil, case .available(let version)? = states[deviceID],
              let device = runtime.deviceInfos().first(where: { $0.id == deviceID && $0.connected }),
              let info = device.firmware, info == checkedDevices[deviceID] else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = warning == nil
            ? FirmwarePresentation.confirmTitle(device: FirmwareTarget(info).name, version: version)
            : FirmwarePresentation.updateNeededTitle
        alert.informativeText = [warning, FirmwarePresentation.confirmMessage].compactMap { $0 }.joined(separator: "\n\n")
        if warning != nil { alert.alertStyle = .warning }
        alert.addButton(withTitle: FirmwarePresentation.upgradeButton)
        alert.addButton(withTitle: warning == nil ? FirmwarePresentation.cancelButton : FirmwarePresentation.laterButton)
        // The menu still works behind the alert, so another confirmation may have been answered meanwhile.
        guard alert.runModal() == .alertFirstButtonReturn, installing == nil,
              states[deviceID] == .available(version: version) else { return }

        installing = deviceID
        set(.installing(version: version), for: deviceID, info: info)
        DiagnosticsLog.shared.log("firmware: installing \(version) on \(device.name) (\(device.root.path))")
        let leds = runtime.leds
        queue.async {
            let install = FirmwareInstall(hold: { leds.hold(deviceID: deviceID) },
                                          release: { leds.releaseHold(deviceID: deviceID, after: $0) })
            let result = Result { try install.run(version: version, on: device.root, info: info) }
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
            results.remove(device.id)
            states[device.id] = .available(version: version)
            onChange?()
            AppServices.showAlert(title: "Firmware upgrade failed", message: message, style: .warning)
        }
    }

    private func set(_ state: FirmwareUpdateState, for deviceID: String, info: FirmwareInfo) {
        results.record(state, for: deviceID, info: info, now: now)
        states[deviceID] = state
        onChange?()
    }
}
