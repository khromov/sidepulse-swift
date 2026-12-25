import Foundation
import SQLite3

/// A Codex command prompt matched to the one tool call it can belong to.
public struct CodexApproval: Sendable, Equatable {
    var statusKey: String
    /// The prompt's entry in the engine's pending permissions.
    var signature: String
    var sessionID: String
    var turnID: String
    var callID: String
    var requestedAt: Date
}

public struct CodexDecision: Sendable, Equatable {
    public var approved: Bool
    public var decidedAt: Date
}

/// PermissionRequest names no tool call and Codex sends no hook for the answer, so a prompt is matched to its
/// PreToolUse by command; an ambiguous one is left to the ordinary hooks.
struct CodexApprovalTracker {
    private struct Command: Equatable {
        var sessionID: String
        var turnID: String
        var signature: String
    }

    static let maxOpenCalls = 1024

    private var openCalls: [(command: Command, callID: String)] = []
    private(set) var waiting: [CodexApproval] = []

    mutating func observe(_ event: HookEvent, signature: String?) {
        guard event.provider == "codex", event.toolName == "Bash", let signature, let sessionID = event.sessionID,
              let turnID = PyText.nonEmptyString(event.raw["turn_id"]) else { return }
        let command = Command(sessionID: sessionID, turnID: turnID, signature: signature)
        let callID = PyText.nonEmptyString(event.raw["tool_use_id"])
        switch event.eventName {
        case "PreToolUse":
            guard let callID else { return }
            openCalls.append((command, callID))
            if openCalls.count > Self.maxOpenCalls { openCalls.removeFirst() }
        case "PostToolUse":
            openCalls.removeAll { $0.command == command && $0.callID == callID }
        case "PermissionRequest":
            waiting.removeAll { $0.statusKey == event.statusKey && $0.signature == signature }
            let candidates = openCalls.filter { $0.command == command }
            guard candidates.count == 1 else { return }
            waiting.append(CodexApproval(statusKey: event.statusKey, signature: signature, sessionID: sessionID,
                                         turnID: turnID, callID: candidates[0].callID, requestedAt: event.loggedAt))
        default:
            break
        }
    }

    mutating func keepWaiting(where isPending: (CodexApproval) -> Bool) {
        waiting.removeAll { !isPending($0) }
    }
}

/// Codex's own runtime log, whose format is undocumented: anything unexpected reads as "no decision yet".
public struct CodexApprovalLog: Sendable {
    public var home: URL

    public init(home: URL) { self.home = home }

    public init(paths: SidePulsePaths) {
        let override = paths.environment["CODEX_SQLITE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        self.init(home: override.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? paths.codexDir)
    }

    private static let decision = TextRegex(
        #"op=ExecApproval \{ id: "([^"\n]+)", turn_id: Some\("([^"\n]+)"\), "#
            + #"decision: (approved|approved_for_session|denied|abort) \}"#)

    private static let query = """
        SELECT ts, ts_nanos, feedback_log_body FROM logs WHERE thread_id = ? AND ts >= ? \
        AND target = 'codex_core::session::handlers' AND feedback_log_body LIKE '%op=ExecApproval {%' \
        ORDER BY ts DESC, ts_nanos DESC, id DESC LIMIT 256
        """

    public func decisions(for approvals: [CodexApproval]) -> [(approval: CodexApproval, decision: CodexDecision)] {
        guard !approvals.isEmpty, let path = newestDatabase() else { return [] }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { return [] }
        sqlite3_busy_timeout(database, 50)
        return approvals.compactMap { approval in
            decision(for: approval, in: database).map { (approval, $0) }
        }
    }

    private func newestDatabase() -> String? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        return names.filter { $0.hasPrefix("logs_") && $0.hasSuffix(".sqlite") }
            .map { home.appendingPathComponent($0).path }
            .compactMap { path -> (path: String, modified: timespec)? in
                var info = stat()
                return stat(path, &info) == 0 ? (path, info.st_mtimespec) : nil
            }
            .max { ($0.modified.tv_sec, $0.modified.tv_nsec) < ($1.modified.tv_sec, $1.modified.tv_nsec) }?.path
    }

    private func decision(for approval: CodexApproval, in database: OpaquePointer?) -> CodexDecision? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, Self.query, -1, &statement, nil) == SQLITE_OK else { return nil }
        // Hook records keep milliseconds, so a finer decision time must not read as earlier than its prompt.
        let requestedMillis = Int64((approval.requestedAt.timeIntervalSince1970 * 1000).rounded(.down))
        let copyText = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, approval.sessionID, -1, copyText) == SQLITE_OK,
              sqlite3_bind_int64(statement, 2, requestedMillis / 1000) == SQLITE_OK else { return nil }
        while sqlite3_step(statement) == SQLITE_ROW {
            let millis = sqlite3_column_int64(statement, 0) * 1000 + sqlite3_column_int64(statement, 1) / 1_000_000
            guard millis >= requestedMillis, let text = sqlite3_column_text(statement, 2) else { continue }
            let body = String(cString: text)
            guard Self.decision.firstGroup(1, in: body) == approval.callID,
                  Self.decision.firstGroup(2, in: body) == approval.turnID,
                  let verdict = Self.decision.firstGroup(3, in: body) else { continue }
            return CodexDecision(approved: verdict.hasPrefix("approved"),
                                 decidedAt: Date(timeIntervalSince1970: Double(millis) / 1000))
        }
        return nil
    }
}
