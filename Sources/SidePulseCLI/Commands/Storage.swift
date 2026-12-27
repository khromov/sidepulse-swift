import Foundation
import SidePulseCore

/// Changes the app's setting along with the devices, or the app would switch them back at its next start.
enum StorageCommand: CLICommand {
    static let actions = ["status", StorageMode.readonly.rawValue, StorageMode.on.rawValue]

    static let spec = CommandSpec(
        name: "storage",
        synopsis: "status|readonly|on [--json]",
        summary: "Show or change whether a SidePulse Pro's card is read-only",
        details: "'readonly' (the default) makes the Pro's card mount read-only on every computer; LEDs and firmware\n"
            + "upgrades still work. 'on' makes it writable, for editing files on it. The Pro saves the mode, which\n"
            + "applies once the card is reinserted. Needs Pro firmware \(FirmwareInfo.readOnlyVersion) or newer.",
        positionals: PositionalSpec(name: "action", choices: actions),
        options: [OptionSpec("json", help: "print the devices as JSON")]
    )

    static func run(_ arguments: ParsedArguments, _ env: CLIEnvironment) throws -> Int32 {
        guard let action = arguments.positionals.first else {
            throw UsageError("the following arguments are required: action")
        }
        let mode = StorageMode(rawValue: action)
        let devices = try FirmwareCommand.findDevices(nil, env).filter { $0.info.model == .pro }
        guard !devices.isEmpty else { throw CommandFailure(message: "No mounted SidePulse Pro found.") }

        var rows: [JSONValue] = []
        var failed = false
        for device in devices {
            do {
                let status = try storage(of: device, change: mode, env)
                rows.append(.object([
                    "serial": .string(device.info.serial), "device": .string(device.root.path),
                    "saved": .string(status.saved.rawValue), "active": .string(status.active.rawValue),
                    "reinsert_required": .bool(status.saved != status.active),
                ]))
                if !arguments.has("json") {
                    env.stdout.line("\(device.info.model.productName) (\(device.root.path), serial \(device.info.serial)): "
                        + FirmwarePresentation.storageLabel(status))
                }
            } catch {
                env.stderr.line("sidepulse storage: \(device.root.path): \(ErrorText.describe(error))")
                failed = true
            }
        }
        if let mode, !rows.isEmpty {
            try SettingsStore(url: env.paths.settingsFile).update { $0.proReadOnly = mode == .readonly }
            if env.app.isRunning(), !AppConnection.isOK(env.app.request("reload-settings", JSONObject(), 3)) {
                env.stderr.line("sidepulse storage: warning: the SidePulse app has not taken over the new setting yet.")
            }
        }
        if arguments.has("json") { env.stdout.line(JSONValue.array(rows).serialized(pretty: true)) }
        return failed ? ExitCode.failure : ExitCode.ok
    }

    private static func storage(of device: FirmwareCommand.Device, change: StorageMode?,
                                _ env: CLIEnvironment) throws -> StorageStatus {
        guard device.info.supportsReadChannel, var status = try env.channel.storage(device.root, nil) else {
            throw CommandFailure(message: "firmware \(device.info.version) cannot make the card read-only. "
                + "Run `sidepulse firmware upgrade --device \(device.root.path)`.")
        }
        guard let change, change != status.saved else { return status }
        status = try env.channel.storage(device.root, change) ?? status
        guard status.saved == change else { throw CommandFailure(message: "the device kept its old setting; try again") }
        return status
    }
}
