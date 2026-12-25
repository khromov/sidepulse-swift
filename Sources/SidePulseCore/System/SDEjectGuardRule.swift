import Foundation

/// SidePulse Pro Eject Prevention, ported from the Python helper `sd_eject_guard.c`: loginwindow ejects a disk
/// that appears while the screen is locked, which is what the built-in SD slot does after a hibernate wake.
public enum SDEjectGuardRule {
    /// Any card in the built-in reader, not only a SidePulse Pro, matched case-sensitively like the Python helper.
    public static func isBuiltInSDReader(deviceProtocol: String?, model: String?) -> Bool {
        (deviceProtocol?.contains("Secure Digital") ?? false) || (model?.contains("SDXC") ?? false)
    }

    public static let dissentMessage = "SidePulse Pro Eject Prevention: keeping SD card attached"
    public static let mountRetryInterval: TimeInterval = 5
}

/// macOS's disk daemon; a client's callbacks die with it and are not restored when launchd restarts it.
public enum DiskArbitrationDaemon {
    public static let pidFile = "/var/run/diskarbitrationd.pid"

    /// Nil while no live daemon has written the file, as during a restart.
    public static func pid(file: String = pidFile) -> pid_t? {
        guard let text = FileUtil.readText(URL(fileURLWithPath: file)),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0,
              kill(pid, 0) == 0 || errno == EPERM else { return nil }
        return pid
    }
}
