import Foundation

/// Antigravity's `hooks.json` holds named groups; SidePulse edits only the one named after it, and like the
/// Claude installer leaves an unchanged document byte-for-byte alone.
public enum AntigravityHookInstaller {
    static let group = "sidepulse"
    private static let fileName = "hooks.json"

    // MARK: Transforms

    public static func installing(into text: String?, cliPath: String) throws -> String {
        let original = try text.flatMap { ClaudeHookInstaller.isBlank($0) ? nil : try document($0) }
        var root = original ?? JSONObject()
        var hooks = try sidePulseGroup(in: root) ?? JSONObject()
        for (event, value) in hooks.entries where !HookProvider.antigravity.events.contains(event) {
            guard case .array(let entries) = value else { continue }
            let kept = entries.compactMap(removingSidePulseHandlers)
            guard kept != entries else { continue }
            hooks[event] = kept.isEmpty ? nil : .array(kept)
        }
        for event in HookProvider.antigravity.events {
            let entries: [JSONValue]
            switch hooks[event] {
            case nil, .null?: entries = []
            case .array(let items)?: entries = items
            default: throw HookInstallError.invalidStructure(path: fileName, message: "\"\(group).\(event)\" is not an array")
            }
            let desired = desiredEntry(event: event, cliPath: cliPath)
            let ours = entries.filter { removingSidePulseHandlers($0) != $0 }
            if ours != [desired] { hooks[event] = .array(entries.compactMap(removingSidePulseHandlers) + [desired]) }
        }
        root[group] = .object(hooks)
        if let text, let original, original == root { return text }
        return JSONValue.object(root).serialized(pretty: true) + "\n"
    }

    public static func uninstalling(from text: String) throws -> String {
        guard !ClaudeHookInstaller.isBlank(text) else { return text }
        var root = try document(text)
        guard var hooks = try sidePulseGroup(in: root) else { return text }
        var removedAny = false
        for (event, value) in hooks.entries {
            guard case .array(let entries) = value else { continue }
            let kept = entries.compactMap(removingSidePulseHandlers)
            guard kept != entries else { continue }
            removedAny = true
            hooks[event] = kept.isEmpty ? nil : .array(kept)
        }
        guard removedAny else { return text }
        let holdsUserHooks = hooks.entries.contains { $0.key != "enabled" }
        root[group] = holdsUserHooks ? .object(hooks) : nil
        return JSONValue.object(root).serialized(pretty: true) + "\n"
    }

    // MARK: Files

    public static func install(paths: SidePulsePaths, cliPath: String, dryRun: Bool, now: Date = Date()) throws -> InstallResult {
        let result = try rewrite(paths, dryRun: dryRun, now: now) { try installing(into: $0, cliPath: cliPath) }
        guard groupDisabled(in: result.text ?? "") else { return result.install }
        var install = result.install
        install.notes.append("the \"\(group)\" group in \(fileName) is turned off (\"enabled\": false); SidePulse left "
            + "that alone, so Antigravity runs no SidePulse hooks until you turn it back on")
        return install
    }

    public static func uninstall(paths: SidePulsePaths, dryRun: Bool, now: Date = Date()) throws -> InstallResult {
        try rewrite(paths, dryRun: dryRun, now: now) { try $0.map(uninstalling) }.install
    }

    private static func rewrite(_ paths: SidePulsePaths, dryRun: Bool, now: Date,
                                _ transform: (String?) throws -> String?) throws -> (install: InstallResult, text: String?) {
        let config = paths.antigravityHooksFile
        let original = try HookConfigFile.read(config)
        let updated: String?
        do {
            updated = try transform(original)
        } catch let error as HookInstallError {
            throw error.at(config.path)
        }
        var backup: URL?
        if let updated, updated != original, !dryRun {
            backup = try HookConfigFile.write(updated, to: config, now: now)
        }
        return (InstallResult(provider: .antigravity, configPath: config, changed: updated != original,
                              backupPath: backup, dryRun: dryRun), updated)
    }

    // MARK: Inspection

    public static func groupDisabled(in text: String) -> Bool {
        (try? JSONValue.parse(text))?[group]?["enabled"] == .bool(false)
    }

    public static func installedEvents(in text: String) -> [String] {
        let commands = handlerCommands(in: text)
        return HookProvider.antigravity.events.filter { event in
            commands.contains { $0.event == event && HookCommand.isCurrentStyleCommand($0.command) }
        }
    }

    public static func hookCLIPaths(in text: String) -> [String] {
        uniqued(handlerCommands(in: text).compactMap { HookCommand.cliPath(of: $0.command) })
    }

    // MARK: Helpers

    private static func document(_ text: String) throws -> JSONObject {
        do {
            guard case .object(let object) = try JSONValue.parse(text) else {
                throw HookInstallError.invalidStructure(path: fileName, message: "the top level is not a JSON object")
            }
            return object
        } catch let error as JSONError {
            throw HookInstallError.invalidJSON(path: fileName, message: error.description)
        }
    }

    private static func sidePulseGroup(in root: JSONObject) throws -> JSONObject? {
        switch root[group] {
        case nil, .null?: return nil
        case .object(let object)?: return object
        default: throw HookInstallError.invalidStructure(path: fileName, message: "\"\(group)\" is not an object")
        }
    }

    /// Only tool events take a matcher; the others list their handlers directly.
    static func desiredEntry(event: String, cliPath: String) -> JSONValue {
        let handler: JSONValue = .object([
            "type": .string("command"),
            "command": .string(HookCommand.command(cliPath: cliPath, provider: .antigravity, event: event)),
            "timeout": JSONValue(HookCommand.timeoutSeconds),
        ])
        guard event == "PreToolUse" || event == "PostToolUse" else { return handler }
        return .object(["matcher": .string("*"), "hooks": .array([handler])])
    }

    private static func removingSidePulseHandlers(_ entry: JSONValue) -> JSONValue? {
        if let command = entry["command"]?.stringValue { return HookCommand.isSidePulseCommand(command) ? nil : entry }
        return ClaudeHookInstaller.removingSidePulseHandlers(entry)
    }

    private static func handlerCommands(in text: String) -> [(event: String, command: String)] {
        guard let hooks = (try? JSONValue.parse(text))?[group]?.objectValue else { return [] }
        return hooks.entries.flatMap { event, value in
            (value.arrayValue ?? []).flatMap { entry in
                ([entry] + (entry["hooks"]?.arrayValue ?? [])).compactMap { handler in
                    handler["command"]?.stringValue.map { (event, $0) }
                }
            }
        }
    }
}
