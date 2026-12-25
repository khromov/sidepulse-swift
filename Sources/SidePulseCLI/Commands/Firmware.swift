import Foundation
import SidePulseCore
import SidePulseFirmware

enum FirmwareCommand: CLICommand {
    static let actions = ["version", "upgrade"]

    static let spec = CommandSpec(
        name: "firmware",
        synopsis: "version|upgrade [--device PATH] [--json] [--version VERSION | --file ZIP] [--all] [--dry-run]",
        summary: "Show or upgrade the firmware of a SidePulse device",
        details: "'version' prints each connected device's model and firmware. 'upgrade' installs the latest\n"
            + "firmware published for the device's model on GitHub (or --version / --file), after verifying the\n"
            + "package; it refuses other models, other Dot hardware revisions and older versions.",
        positionals: PositionalSpec(name: "action", choices: actions),
        options: [
            OptionSpec("device", value: "PATH", help: "device volume (default: auto-discover)"),
            OptionSpec("json", help: "version: print the devices as JSON"),
            OptionSpec("version", value: "VERSION", help: "upgrade: install this release, such as 1.1.0"),
            OptionSpec("file", value: "ZIP", help: "upgrade: install a downloaded sidepulse-MODEL-VERSION-ota.zip"),
            OptionSpec("all", help: "upgrade: upgrade every connected device"),
            OptionSpec("dry-run", help: "upgrade: download and verify the package without writing it"),
        ]
    )

    struct Device: Equatable {
        var root: URL
        var info: FirmwareInfo
    }

    static func run(_ arguments: ParsedArguments, _ env: CLIEnvironment) throws -> Int32 {
        guard let action = arguments.positionals.first else {
            throw UsageError("the following arguments are required: action")
        }
        let upgradeOnly = ["version", "file", "all", "dry-run"].filter { arguments.has($0) || arguments.value($0) != nil }
        if action == "version" {
            if let option = upgradeOnly.first { throw UsageError("--\(option) can only be combined with upgrade") }
            return try printVersions(arguments, env)
        }
        if arguments.has("json") { throw UsageError("--json can only be combined with version") }
        if arguments.value("version") != nil, arguments.value("file") != nil {
            throw UsageError("argument --file: not allowed with argument --version")
        }
        if arguments.has("all"), arguments.value("device") != nil {
            throw UsageError("argument --all: not allowed with argument --device")
        }
        return try upgrade(arguments, env)
    }

    static func printVersions(_ arguments: ParsedArguments, _ env: CLIEnvironment) throws -> Int32 {
        let devices = try findDevices(arguments.value("device"), env)
        if arguments.has("json") {
            let rows = devices.map { device -> JSONValue in
                var row: JSONObject = [
                    "model": .string(device.info.model.productName),
                    "version": .string(device.info.version),
                    "serial": .string(device.info.serial),
                    "device": .string(device.root.path),
                ]
                if device.info.model == .dot { row["board_revision"] = device.info.boardRevision.map { JSONValue($0) } ?? .null }
                return .object(row)
            }
            env.stdout.line(JSONValue.array(rows).serialized(pretty: true))
        } else {
            for device in devices {
                env.stdout.line("\(FirmwareTarget(device.info).name): \(device.info.version)  "
                    + "(\(device.root.path), serial \(device.info.serial))")
            }
        }
        return ExitCode.ok
    }

    /// With `--all`, one device's failure never stops the others.
    static func upgrade(_ arguments: ParsedArguments, _ env: CLIEnvironment) throws -> Int32 {
        let devices = try findDevices(arguments.value("device"), env)
        guard devices.count == 1 || arguments.has("all") else {
            throw CommandFailure(message: "Multiple SidePulse devices found. Select one with --device or upgrade all with --all:\n"
                + devices.map { "  \($0.root.path) (\(FirmwareTarget($0.info).name))" }.joined(separator: "\n"))
        }
        var packages: [FirmwareTarget: FirmwarePackage] = [:]
        var failed = false
        for device in devices {
            do {
                try upgrade(device, packages: &packages, arguments, env)
            } catch where devices.count > 1 {
                env.stderr.line("sidepulse firmware: \(device.root.path): \(ErrorText.describe(error))")
                failed = true
            }
        }
        return failed ? ExitCode.failure : ExitCode.ok
    }

    private static func upgrade(_ device: Device, packages: inout [FirmwareTarget: FirmwarePackage],
                                _ arguments: ParsedArguments, _ env: CLIEnvironment) throws {
        let target = FirmwareTarget(device.info)
        env.stdout.line("\(target.name): firmware \(device.info.version) (\(device.root.path))")
        let file = arguments.value("file").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        let package = try packages[target] ?? FirmwareReleases(download: env.download)
            .loadPackage(target: target, version: arguments.value("version"), file: file)
        packages[target] = package
        guard try package.isUpgrade(from: device.info.version) else {
            env.stdout.line("\(target.name) is already on firmware \(package.version).")
            return
        }
        if arguments.has("dry-run") {
            env.stdout.line("Would upgrade \(target.name) from \(device.info.version) to \(package.version). "
                + "Package verified; no files written.")
            return
        }
        env.stdout.line("Sending firmware \(package.version). Keep the device connected.")
        try package.transfer(to: device.root, expecting: device.info)
        env.stdout.line("Firmware \(package.version) transferred. Leave the device connected for at least 10 seconds "
            + "while it applies the update and restarts, then run `sidepulse firmware version` to confirm the "
            + "installation. If its drive does not come back, reconnect it.")
    }

    /// Discovered volumes whose STATUS.TXT names no SidePulse model are skipped; an explicit `--device` is not.
    static func findDevices(_ devicePath: String?, _ env: CLIEnvironment) throws -> [Device] {
        if let devicePath {
            let root = volume(forDevicePath: devicePath)
            return [Device(root: root, info: try FirmwareInfo.read(volume: root))]
        }
        let devices = DeviceDiscovery.discover(roots: env.mountRoots, fileName: DeviceStatusFile.fileName)
            .compactMap { candidate in
                (try? FirmwareInfo.read(volume: candidate.root)).map { Device(root: candidate.root, info: $0) }
            }
        guard !devices.isEmpty else {
            throw CommandFailure(message: "No mounted SidePulse device found. Connect it or pass --device /path/to/drive.")
        }
        return devices
    }

    static func volume(forDevicePath path: String) -> URL {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let deviceFiles = [DeviceDiscovery.fileName, DeviceStatusFile.fileName, FirmwareWriter.fileName]
        return deviceFiles.contains(url.lastPathComponent.uppercased()) ? url.deletingLastPathComponent() : url
    }
}
