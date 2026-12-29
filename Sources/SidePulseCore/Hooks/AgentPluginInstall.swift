import Darwin
import Foundation

/// OpenCode and Pi have no shell-hook config, so SidePulse owns one script file in each agent's config directory that
/// turns the agent's events into `hook-log` records.
public protocol AgentPluginInstaller {
    static var provider: HookProvider { get }
    static func source(cliPath: String) -> String
    /// Runs the agent's binary, so the app's menu never asks for it.
    static func versionProblem(paths: SidePulsePaths) -> String?
}

extension HookProvider {
    var plugin: (any AgentPluginInstaller.Type)? {
        switch self {
        case .opencode: return OpenCodePluginInstaller.self
        case .pi: return PiExtensionInstaller.self
        case .claude, .codex, .antigravity: return nil
        }
    }
}

extension AgentPluginInstaller {
    /// A file is ours only with this exact line, so a user's own `sidepulse.js` is never replaced or deleted.
    public static var marker: String { "// sidepulse hook-log --provider \(provider.rawValue)" }
    static var cliLinePrefix: String { "const CLI = " }

    public static func isSidePulsePlugin(_ text: String) -> Bool {
        lines(of: text).contains { $0 == marker }
    }

    public static func cliPath(in text: String) -> String? {
        guard let line = lines(of: text).first(where: { $0.hasPrefix(cliLinePrefix) }) else { return nil }
        return (try? JSONValue.parse(String(line.dropFirst(cliLinePrefix.count))))?.stringValue
    }

    /// The agent still runs a CRLF copy, and Swift treats `"\r\n"` as one Character, so splitting on `"\n"` misses it.
    static func lines(of text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" })
    }

    /// Looks for the quoted event names, so a plugin written by an older SidePulse shows as partial.
    public static func installedEvents(in text: String) -> [String] {
        provider.events.filter { text.contains("\"\($0)\"") }
    }

    /// Doctor compares the whole file with `source`, because a logic change keeps every event name.
    public static var outdatedProblem: String {
        "written by another SidePulse version; run 'sidepulse install \(provider.rawValue)' to update it"
    }

    public static func install(paths: SidePulsePaths, cliPath: String, dryRun: Bool, now: Date = Date()) throws -> InstallResult {
        let file = provider.configFile(paths)
        let desired = source(cliPath: cliPath)
        let original = try HookConfigFile.read(file)
        if let original, !isSidePulsePlugin(original) { throw HookInstallError.notOurs(path: file.path) }
        let changed = original != desired
        var backup: URL?
        if changed && !dryRun {
            backup = try HookConfigFile.write(desired, to: file, now: now)
        }
        let notes = dryRun ? [] : [versionProblem(paths: paths)].compactMap { $0 }
        return InstallResult(provider: provider, configPath: file, changed: changed, backupPath: backup, dryRun: dryRun, notes: notes)
    }

    /// Needs no backup because install regenerates the file.
    public static func uninstall(paths: SidePulsePaths, dryRun: Bool) throws -> InstallResult {
        let file = provider.configFile(paths)
        guard let original = try HookConfigFile.read(file) else {
            return InstallResult(provider: provider, configPath: file, changed: false, dryRun: dryRun)
        }
        guard isSidePulsePlugin(original) else {
            return InstallResult(provider: provider, configPath: file, changed: false, dryRun: dryRun,
                                 notes: ["left it alone: it was not written by SidePulse"])
        }
        if !dryRun {
            try FileUtil.ensureWritable(file)
            try FileManager.default.removeItem(at: file)
        }
        return InstallResult(provider: provider, configPath: file, changed: true, dryRun: dryRun)
    }

    static func findBinary(_ name: String, firstIn directory: URL, paths: SidePulsePaths) -> String? {
        let dirs = [directory.path]
            + (paths.environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        return dirs.map { "\($0)/\(name)" }.first { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
                && FileManager.default.isExecutableFile(atPath: path)
        }
    }

    /// Reads without blocking after exit, so a leftover child holding the pipe open cannot hang install.
    static func version(of binary: String, timeout: TimeInterval = 5) -> String? {
        autoreleasepool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["--version"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            let exited = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in exited.signal() }
            do { try process.run() } catch { return nil }
            guard exited.wait(timeout: .now() + timeout) == .success else {
                process.terminate()
                return nil
            }
            let fd = pipe.fileHandleForReading.fileDescriptor
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            var buffer = [UInt8](repeating: 0, count: 512)
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { return nil }
            return parseVersion(String(decoding: buffer[0..<count], as: UTF8.self))
        }
    }

    static func parseVersion(_ output: String) -> String? {
        output.split(whereSeparator: { $0.isWhitespace }).lazy
            .map { $0.hasPrefix("v") ? $0.dropFirst() : $0 }
            .first { $0.first?.isNumber == true && $0.contains(".") }
            .map(String.init)
    }

    // MARK: The script's queue

    /// Expects the script to define `CLI`, `ORIGIN` and `S`, its state on `globalThis` with a `queue` array.
    static var queueConstants: String {
        #"""
        // A full queue sheds tool records first, since a lost Stop or PermissionRequest would leave a row stuck.
        const SHEDDABLE = new Set(["PreToolUse", "PostToolUse"])
        const HOOK = ["hook-log", "--provider", "\#(provider.rawValue)"]
        """#
    }

    static func queueFunctions(oneShotCommand: String) -> String {
        #"""
        // hook-log trims these fields anyway; capping them here keeps a pasted file under the CLI's stdin limit.
        function cut(text, max) {
          return typeof text === "string" && text.length > max ? text.slice(0, max) : text
        }

        // One CLI at a time, because two CLIs started back to back can append their records out of order.
        function send(record) {
          S.queue.push({ name: record.hook_event_name, payload: JSON.stringify({ ...record, ...ORIGIN }) })
          if (S.queue.length > 200) S.queue.splice(Math.max(0, S.queue.findIndex((item) => SHEDDABLE.has(item.name))), 1)
          if (!S.running) next()
        }

        function next() {
          const item = S.queue.shift()
          S.running = item && { payload: item.payload }
          if (!item) return
          let done = false, child
          const finish = () => { if (!done) { done = true; clearTimeout(timer); next() } }
          // A hung CLI dies with its process group before the next one starts, so none pile up or write out of order.
          const timer = setTimeout(() => {
            try { process.kill(-child.pid, "SIGKILL") } catch {}
            finish()
          }, 2000)
          timer.unref?.()
          try {
            S.running.child = child = spawn(CLI, HOOK, { detached: true, stdio: ["pipe", "ignore", "ignore"] })
            child.on("error", finish).on("exit", finish).unref()
            child.stdin.on("error", () => {})
            child.stdin.end(item.payload)
          } catch { finish() }
        }

        // `\#(oneShotCommand)` exits right after its last event, which would lose the records still queued then.
        function flush() {
          const { payload, child } = S.running ?? {}
          // The running CLI may not have its record yet; killing it first keeps it from writing after the ones sent here.
          try { if (child) process.kill(-child.pid, "SIGKILL") } catch {}
          const deadline = Date.now() + 5000
          for (const input of [payload, ...S.queue.splice(0).map((item) => item.payload)]) {
            const timeout = deadline - Date.now()
            if (input === undefined || timeout <= 0) continue
            try { spawnSync(CLI, HOOK, { input, timeout, stdio: ["pipe", "ignore", "ignore"] }) } catch {}
          }
        }
        if (!S.exiting) { S.exiting = true; process.once("exit", flush) }
        """#
    }
}
