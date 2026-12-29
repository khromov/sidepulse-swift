import Darwin
import Foundation

/// Reads what a Codex hook payload leaves out from the session's own rollout file. It runs in the hook, so only
/// the answers are logged and never the transcript or its path.
enum CodexTranscript {
    static let maxHeaderBytes = 8 << 20
    static let maxTailBytes = 2 << 20

    private static let suggestionPrompt = "This is an app-generated request for a suggested next user message. "
        + "The user did not write this message."

    // MARK: Internal sessions

    /// Prompt suggestions and memory consolidation run as sessions the user never started.
    static func isInternalSession(_ payload: JSONObject, codexHome: URL? = nil) -> Bool {
        isSuggestionRequest(payload) || isMemoryRequest(payload, codexHome: codexHome) || isMemoryConsolidation(payload)
    }

    private static func isSuggestionRequest(_ payload: JSONObject) -> Bool {
        promptWithoutTranscript(payload)?.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { String($0) == suggestionPrompt } ?? false
    }

    private static func promptWithoutTranscript(_ payload: JSONObject) -> String? {
        guard payload["hook_event_name"] == .string("UserPromptSubmit"),
              payload["transcript_path"]?.isNull ?? true else { return nil }
        return payload["prompt"]?.stringValue
    }

    /// The openings of Codex's own prompt templates, by the folder in its home each job runs in.
    private static let memoryPrompts = [
        "memories": "## Memory Writing Agent:",
        "memories_v2": "Consolidate the supplied rollout summaries into `memory_summary.md`",
    ]

    /// Newer Codex runs memory jobs without a transcript that could mark them; the folder and the prompt must both
    /// match, because a wrong match would hide a session of the user's.
    private static func isMemoryRequest(_ payload: JSONObject, codexHome: URL?) -> Bool {
        guard let codexHome, let prompt = promptWithoutTranscript(payload),
              let cwd = PyText.nonEmptyString(payload["cwd"]) else { return false }
        // Codex resolves symlinks in its home, which may not be how the environment spells it.
        let folder = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
        guard let opening = memoryPrompts.first(where: {
            codexHome.appendingPathComponent($0.key).resolvingSymlinksInPath().path == folder
        })?.value else { return false }
        // The templates are hard-wrapped, so a line break can fall between any two words.
        let words = opening.split(separator: " ")
        return prompt.split(maxSplits: words.count, whereSeparator: \.isWhitespace).starts(with: words)
    }

    private static func isMemoryConsolidation(_ payload: JSONObject) -> Bool {
        guard let sessionID = PyText.nonEmptyString(payload["session_id"]),
              let path = PyText.nonEmptyString(payload["transcript_path"]),
              let line = firstLine(path: path), line.range(of: Data(memoryMarker.utf8)) != nil,
              let row = try? JSONValue.parse(line), row["type"] == .string("session_meta"),
              let meta = row["payload"], meta["id"] == .string(sessionID) else { return false }
        let marker = JSONValue.string(memoryMarker)
        return meta["source"]?["internal"] == marker || meta["source"]?["subagent"] == marker
    }

    private static let memoryMarker = "memory_consolidation"

    // MARK: Plan review

    /// Codex ends the turn with a plain Stop when it shows "Implement this plan?", so this asks for the matching
    /// Plan-mode turn; missing or unreadable evidence leaves the Stop as a normal one.
    static func hasPendingPlan(_ payload: JSONObject) -> Bool {
        guard payload["hook_event_name"] == .string("Stop"), PyText.nonEmptyString(payload["agent_id"]) == nil,
              let sessionID = payload["session_id"]?.stringValue, UUID(uuidString: sessionID) != nil,
              let turnID = PyText.nonEmptyString(payload["turn_id"]) else { return false }
        let message = payload["last_assistant_message"]?.stringValue.flatMap { PyText.strip($0).isEmpty ? nil : $0 }
        if let message, !isProposedPlan(message) { return false }
        guard let path = payload["transcript_path"]?.stringValue, path.hasPrefix("/"),
              path.hasSuffix(sessionID + ".jsonl"), let rows = tailRows(path: path) else { return false }

        var currentTurn: String?
        var planMode = false
        var aborted = false
        var final: String?
        for row in rows {
            guard let body = row["payload"], body.objectValue != nil else { continue }
            let kind = body["type"]?.stringValue
            if row["type"] == .string("turn_context") {
                currentTurn = body["turn_id"]?.stringValue
                planMode = body["collaboration_mode"]?["mode"] == .string("plan")
                aborted = false
                final = nil
            } else if currentTurn == turnID, planMode {
                if row["type"] == .string("response_item"), kind == "message" {
                    if body["role"] == .string("user") {
                        final = nil
                    } else if body["role"] == .string("assistant"),
                              ["final", "final_answer"].contains(body["phase"]?.stringValue) {
                        let owner = body["internal_chat_message_metadata_passthrough"]?["turn_id"]
                        final = owner == nil || owner == .string(turnID) ? text(of: body["content"]) : nil
                    }
                } else if row["type"] == .string("event_msg"), kind == "turn_aborted" || kind == "task_aborted" {
                    aborted = true
                    final = nil
                }
            }
        }
        guard currentTurn == turnID, planMode, !aborted, let candidate = message ?? final else { return false }
        return isProposedPlan(candidate)
    }

    private static func text(of content: JSONValue?) -> String? {
        guard let items = content?.arrayValue else { return content?.stringValue }
        return items.compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    /// A plan quoted inside a code fence is an example, not the plan Codex renders.
    static func isProposedPlan(_ text: String) -> Bool {
        var visible: [String] = []
        var fence: String?
        for line in PyText.splitLines(text) {
            if let marker = fenceMarker.firstGroup(1, in: line) {
                if let open = fence {
                    if marker.first == open.first, marker.count >= open.count { fence = nil }
                } else {
                    fence = marker
                }
            } else if fence == nil {
                visible.append(line)
            }
        }
        guard let body = plan.firstGroup(1, in: visible.joined(separator: "\n")) else { return false }
        return !PyText.strip(body).isEmpty
    }

    private static let fenceMarker = TextRegex(#"^\s*(`{3,}|~{3,})"#)
    private static let plan = TextRegex(#"^\s*<proposed_plan>\s*\n(.+?)\n\s*</proposed_plan>\s*$"#,
                                        options: [.anchorsMatchLines, .dotMatchesLineSeparators])

    // MARK: Files

    private static func withRegularFile<T>(_ path: String, _ body: (Int32, off_t) -> T?) -> T? {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return body(fd, info.st_size)
    }

    private static func firstLine(path: String) -> Data? {
        withRegularFile(path) { fd, _ in
            var line = Data()
            var chunk = [UInt8](repeating: 0, count: 64 << 10)
            while line.count <= maxHeaderBytes {
                let count = read(fd, &chunk, chunk.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                if let newline = chunk[..<count].firstIndex(of: UInt8(ascii: "\n")) {
                    line.append(contentsOf: chunk[..<newline])
                    return line.count <= maxHeaderBytes ? line : nil
                }
                line.append(contentsOf: chunk[..<count])
            }
            return line.count <= maxHeaderBytes ? line : nil
        }
    }

    private static func tailRows(path: String) -> [JSONValue]? {
        withRegularFile(path) { fd, size in
            let start = max(0, size - off_t(maxTailBytes))
            var data = Data(count: Int(size - start))
            let count = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, start) }
            guard count >= 0 else { return nil }
            var lines = data.prefix(count).split(separator: UInt8(ascii: "\n"))
            if start > 0, !lines.isEmpty { lines.removeFirst() }
            return lines.compactMap { try? JSONValue.parse(Data($0)) }
        }
    }
}
