import Darwin
import Foundation

/// Runs inside every agent hook, so it never throws, never blocks for long and always returns 0. It writes to
/// stdout only for Antigravity, which requires a reply (Claude injects hook stdout into the model context).
public enum HookRuntime {
    public static func run(arguments: [String], stdin: Data, environment: [String: String],
                           paths: SidePulsePaths, now: Date = Date()) -> Int32 {
        guard let provider = providerArgument(arguments) else { return 0 }
        let record = makeRecord(provider: provider, event: argument("--event", in: arguments), payload: stdin, now: now,
                                origin: OriginDetector.detect(provider: provider, environment: environment),
                                codexHome: paths.codexDir)
        // A payload without an event name, such as a hand-run command with no input, carries no status.
        guard record["hook_event_name"] != nil else { return 0 }
        let line = JSONValue.object(record).serialized()

        // The log is the durable record, independent of the socket, so a dead runtime never loses the event.
        try? HookLogStore.append(line: line, to: paths.logFile(for: provider.rawValue))

        // Built by concatenation so the record is serialized only once.
        if !eventSocketDisabled(environment) {
            let message = "{\"provider\":" + JSONValue.string(provider.rawValue).serialized() + ",\"line\":" + line + "}"
            EventSocketClient.send(Data(message.utf8), socketPath: paths.socketPath,
                                   timeout: SidePulseConstants.hookSendTimeout)
        }
        return 0
    }

    public static func runFromProcess(arguments: [String]) -> Int32 {
        let environment = ProcessInfo.processInfo.environment
        let status = run(arguments: arguments, stdin: readStandardInput(), environment: environment,
                         paths: SidePulsePaths(environment: environment))
        if let reply = reply(arguments: arguments) {
            signal(SIGPIPE, SIG_IGN)
            _ = FileUtil.writeAll(STDOUT_FILENO, Data((reply + "\n").utf8))
        }
        return status
    }

    /// Given even for input that could not be read, so a broken payload never blocks Antigravity's tool call.
    public static func reply(arguments: [String]) -> String? {
        guard providerArgument(arguments) == .antigravity else { return nil }
        return AntigravityHook.reply(event: argument("--event", in: arguments))
    }

    /// Agents write the payload at once and close stdin, so this only stops a writer that never closes from
    /// hanging the hook.
    public static let standardInputTimeout: TimeInterval = 3

    public static let standardInputMaxBytes = 16 << 20

    /// Drains input past `maxBytes` so the agent never blocks on a full pipe, and returns empty data on a
    /// terminal so running the command by hand never waits for input.
    public static func readStandardInput(maxBytes: Int = standardInputMaxBytes,
                                         timeout: TimeInterval = standardInputTimeout) -> Data {
        guard isatty(STDIN_FILENO) == 0 else { return Data() }
        return readInput(fd: STDIN_FILENO, maxBytes: maxBytes, timeout: timeout)
    }

    /// Polls before every read so neither a silent writer nor `EAGAIN` from an inherited non-blocking pipe
    /// can lose data or stall past the deadline.
    static func readInput(fd: Int32, maxBytes: Int, timeout: TimeInterval) -> Data {
        let deadline = SocketDeadline(after: timeout)
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
        while UnixSocket.wait(fd, for: POLLIN, deadline: deadline) {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                let keep = min(count, maxBytes - data.count)
                if keep > 0 { data.append(contentsOf: chunk[0..<keep]) }
            } else if count == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
                return data
            }
        }
        return data
    }

    /// Python-era hook commands also pass `--log PATH` / `--event E`, so every other argument is ignored.
    public static func providerArgument(_ arguments: [String]) -> HookProvider? {
        argument("--provider", in: arguments)
            .flatMap { HookProvider(rawValue: $0.trimmingCharacters(in: .whitespaces).lowercased()) }
    }

    private static func argument(_ name: String, in arguments: [String]) -> String? {
        var value: String?
        var remaining = arguments.makeIterator()
        while let argument = remaining.next() {
            if argument == name {
                value = remaining.next()
            } else if argument.hasPrefix(name + "=") {
                value = String(argument.dropFirst(name.count + 1))
            }
        }
        return value
    }

    public static func eventSocketDisabled(_ environment: [String: String]) -> Bool {
        let value = (environment["SIDEPULSE_DISABLE_EVENT_SOCKET"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return ["1", "true", "yes"].contains(value)
    }

    public static let defaultFieldLimit = 1024

    /// Every field is length-capped so a hostile payload can never produce an oversized record; an origin in the
    /// payload, such as the OpenCode plugin's, wins over the detected one.
    public static func makeRecord(provider: HookProvider, event: String? = nil, payload: Data, now: Date,
                                  origin: String?, codexHome: URL? = nil) -> JSONObject {
        var record = JSONObject()
        record["logged_at"] = .string(TimeFormat.iso8601Millis(now))

        let parsed: JSONValue
        if payload.isEmpty {
            parsed = .object(JSONObject())
        } else {
            do {
                parsed = try JSONValue.parse(payload)
            } catch {
                return parseErrorRecord(record, message: String(describing: error))
            }
        }
        guard case .object(var raw) = parsed else {
            return parseErrorRecord(record, message: "Expected a JSON object, got \(typeName(parsed))")
        }
        if provider == .codex, case .object(let inner)? = raw["event"], raw["hook_event_name"] == nil {
            raw = inner
        }
        if provider == .antigravity {
            guard let normalized = AntigravityHook.normalized(raw, event: event) else { return record }
            raw = normalized
        }

        func scalar(_ key: String, limit: Int = defaultFieldLimit) -> JSONValue? {
            switch raw[key] {
            case .string(let s)? where !s.isEmpty: return .string(truncated(s, to: limit))
            case .number(let n)? where n.utf8.count <= limit: return .number(n)
            default: return nil
            }
        }

        record["hook_event_name"] = scalar("hook_event_name")
        record["session_id"] = scalar("session_id")
        record["agent_id"] = scalar("agent_id")
        record["cwd"] = scalar("cwd")
        record["tool_name"] = scalar("tool_name")

        if case .string(let command)? = raw["tool_input"]?["command"] {
            record["tool_input"] = .object(["command": .string(truncated(command, to: 2000))])
        }

        if let response = raw["tool_response"], !response.isNull {
            switch response {
            case .object(let object):
                var kept = JSONObject()
                for key in ["interrupted", "success", "exit_code", "accepted"] {
                    if let value = object[key].flatMap({ bounded($0, limit: defaultFieldLimit) }) { kept[key] = value }
                }
                if !kept.isEmpty { record["tool_response"] = .object(kept) }
            case .string(let text):
                record["tool_response"] = .string(truncated(text, to: 500))
            default:
                break
            }
            record["tool_response_failed"] = .bool(ModeClassifier.toolResponseLooksFailed(response))
        }

        record["prompt"] = scalar("prompt", limit: 4000)
        record["last_assistant_message"] = scalar("last_assistant_message", limit: 2000)
        record["message"] = scalar("message", limit: 2000)
        record["notification_type"] = scalar("notification_type")
        record["error_details"] = scalar("error_details", limit: 500)
        if let ids = backgroundTaskIDs(raw["background_tasks"]) {
            record["background_task_ids"] = .array(ids.map(JSONValue.string))
        }

        record["session_title"] = scalar("session_title")
        if raw["fully_idle"] == .bool(false) { record["fully_idle"] = .bool(false) }
        if raw["source"] == .string("compact") { record["source"] = .string("compact") }
        if provider == .codex {
            record["turn_id"] = scalar("turn_id")
            record["tool_use_id"] = scalar("tool_use_id")
            if CodexTranscript.isInternalSession(raw, codexHome: codexHome) { record["internal_session"] = .bool(true) }
            if CodexTranscript.hasPendingPlan(raw) { record["plan_review"] = .bool(true) }
        }

        record["agent_origin"] = scalar("agent_origin") ?? origin.map(JSONValue.string)
        return record
    }

    private static func parseErrorRecord(_ base: JSONObject, message: String) -> JSONObject {
        var record = base
        record["hook_event_name"] = .string("ParseError")
        record["parse_error"] = .string(truncated(message, to: 500))
        return record
    }

    private static func typeName(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case .bool: return "a boolean"
        case .number: return "a number"
        case .string: return "a string"
        case .array: return "an array"
        case .object: return "an object"
        }
    }

    static let maxBackgroundTasks = 32
    static let maxBackgroundTaskIDLength = 128

    /// The engine closes subagent rows that a parent Stop does not list, so a list that cannot be kept whole
    /// counts as absent.
    static func backgroundTaskIDs(_ value: JSONValue?) -> [String]? {
        guard case .array(let tasks)? = value, tasks.count <= maxBackgroundTasks else { return nil }
        var ids: [String] = []
        for task in tasks {
            guard case .string(let id)? = task["id"], !id.isEmpty,
                  id.unicodeScalars.count <= maxBackgroundTaskIDLength else { return nil }
            ids.append(id)
        }
        return ids
    }

    static func bounded(_ value: JSONValue, limit: Int) -> JSONValue? {
        switch value {
        case .null, .bool: return value
        case .number(let literal): return literal.utf8.count <= limit ? value : nil
        case .string(let text): return .string(truncated(text, to: limit))
        case .array, .object: return nil
        }
    }

    /// Counts Unicode scalars to match Python's `len`.
    static func truncated(_ text: String, to limit: Int) -> String {
        let scalars = text.unicodeScalars
        guard let end = scalars.index(scalars.startIndex, offsetBy: limit, limitedBy: scalars.endIndex),
              end != scalars.endIndex else { return text }
        return String(scalars[..<end])
    }
}

public enum HookLogStore {
    /// Concurrent hook processes rotate at most once because the rename happens under an `flock` on the old
    /// file and only if the path still names that file; a busy lock skips rotation so a reader never stalls
    /// the agent.
    public static func append(line: String, to url: URL, rotateAt: Int = SidePulseConstants.logRotateBytes) throws {
        let path = url.path
        var (fd, info) = try openForAppend(path)
        if rotateAt > 0, Int(info.st_size) > rotateAt {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                var current = stat()
                if stat(path, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino {
                    rename(path, path + ".1")
                }
                flock(fd, LOCK_UN)
            }
            close(fd)
            (fd, info) = try openForAppend(path)
        }
        defer { close(fd) }
        // A torn earlier write would otherwise swallow this record into its unparseable line.
        let record = (endsMidLine(fd, size: info.st_size) ? "\n" : "") + line + "\n"
        guard FileUtil.writeAll(fd, Data(record.utf8)) else { throw FileUtil.posixError("write \(path)") }
    }

    private static func endsMidLine(_ fd: Int32, size: off_t) -> Bool {
        guard size > 0 else { return false }
        var last: UInt8 = 0
        return pread(fd, &last, 1, size - 1) == 1 && last != UInt8(ascii: "\n")
    }

    /// Non-blocking and regular-files-only so a FIFO or device at the log path can never hang the hook;
    /// read access is for `endsMidLine`.
    private static func openForAppend(_ path: String) throws -> (Int32, stat) {
        let flags = O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC | O_NONBLOCK
        var fd = open(path, flags, 0o600)
        if fd < 0 && errno == ENOENT {
            let dir = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            fd = open(path, flags, 0o600)
        }
        guard fd >= 0 else { throw FileUtil.posixError("open \(path)") }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EFTYPE),
                          userInfo: [NSLocalizedDescriptionKey: "\(path) is not a regular file"])
        }
        return (fd, info)
    }
}
