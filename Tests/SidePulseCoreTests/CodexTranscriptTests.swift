import SQLite3
import XCTest
@testable import SidePulseCore

final class CodexTranscriptTests: XCTestCase {
    private var root: URL!
    private let session = "11111111-1111-4111-8111-111111111111"
    private let turn = "22222222-2222-4222-8222-222222222222"

    override func setUp() {
        super.setUp()
        root = IPCTestSupport.makeShortTempDir()
    }

    override func tearDown() {
        IPCTestSupport.remove(root)
        super.tearDown()
    }

    private func transcript(_ rows: [String]) throws -> URL {
        let url = root.appendingPathComponent("rollout-2026-10-27-\(session).jsonl")
        try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url
    }

    // MARK: Plan review

    private func context(_ turn: String, mode: String = "plan") -> String {
        #"{"type":"turn_context","payload":{"turn_id":"\#(turn)","collaboration_mode":{"mode":"\#(mode)"}}}"#
    }

    private func answer(_ text: String, phase: String = "final_answer", owner: String? = nil) -> String {
        let content = JSONValue.array([.object(["type": .string("output_text"), "text": .string(text)])]).serialized()
        return #"{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"\#(phase)","content":\#(content),"#
            + #""internal_chat_message_metadata_passthrough":{"turn_id":"\#(owner ?? turn)"}}}"#
    }

    private let plan = "<proposed_plan>\n### Test plan\n\n1. Run `sleep 5`.\n</proposed_plan>"
    private let done = #"{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":null}}"#

    private func stop(_ rows: [String], _ change: (inout JSONObject) -> Void = { _ in }) throws -> AgentMode? {
        var payload: JSONObject = [
            "hook_event_name": .string("Stop"), "session_id": .string(session), "turn_id": .string(turn),
            "last_assistant_message": .null, "transcript_path": .string(try transcript(rows).path),
        ]
        change(&payload)
        let record = HookRuntime.makeRecord(provider: .codex, payload: Data(JSONValue.object(payload).serialized().utf8),
                                            now: Date(), origin: nil)
        XCTAssertNil(record["transcript_path"], "the log never names the transcript")
        return EventParser.parseRecord(provider: "codex", object: record).flatMap(ModeClassifier.mode)
    }

    func testRecordedPlanReviewWaits() throws {
        XCTAssertEqual(try stop([context(turn), answer(plan), done]), .waitingForInput)
        XCTAssertEqual(try stop([context(turn)]) { $0["last_assistant_message"] = .string(self.plan) }, .waitingForInput)
    }

    func testOnlyTheCurrentPlanTurnWaits() throws {
        let cases: [(String, [String], (inout JSONObject) -> Void)] = [
            ("default mode", [context(turn, mode: "default"), answer(plan)], { _ in }),
            ("another turn", [context("other"), answer(plan)], { _ in }),
            ("a newer turn", [context(turn), answer(plan), context("new")], { _ in }),
            ("commentary", [context(turn), answer(plan, phase: "commentary")], { _ in }),
            ("no plan", [context(turn), answer("The task is complete.")], { _ in }),
            ("a fenced example", [context(turn), answer("Example:\n~~~xml\n\(plan)\n~~~")], { _ in }),
            ("another turn's message", [context(turn), answer(plan, owner: "other")], { _ in }),
            ("aborted", [context(turn), answer(plan), #"{"type":"event_msg","payload":{"type":"turn_aborted"}}"#], { _ in }),
            ("a plain answer", [context(turn), answer(plan)], { $0["last_assistant_message"] = .string("Done.") }),
            ("another session", [context(turn), answer(plan)], { $0["session_id"] = .string("33333333-3333-4333-8333-333333333333") }),
            ("a relative path", [context(turn), answer(plan)], { $0["transcript_path"] = .string("rollout-\(self.session).jsonl") }),
            ("a missing file", [context(turn), answer(plan)], { $0["transcript_path"] = .string("/nonexistent/\(self.session).jsonl") }),
            ("a subagent", [context(turn), answer(plan)], { $0["agent_id"] = .string("sub") }),
        ]
        for (name, rows, change) in cases { XCTAssertEqual(try stop(rows, change), .completed, name) }
    }

    func testPlanReviewHoldsUntilTheNextTurn() {
        let engine = StatusEngine()
        func ingest(_ event: String, at offset: TimeInterval, _ extra: JSONObject = [:]) -> AgentMode? {
            var line: JSONObject = ["hook_event_name": .string(event), "session_id": .string("s"),
                                    "logged_at": .string(TimeFormat.iso8601Millis(Date(timeIntervalSince1970: 1_790_000_000 + offset)))]
            for (key, value) in extra { line[key] = value }
            engine.ingest(provider: "codex", line: line)
            return engine.statuses["codex:session:s"]?.mode
        }
        XCTAssertEqual(ingest("Stop", at: 0, ["plan_review": .bool(true)]), .waitingForInput)
        XCTAssertEqual(ingest("PostToolUse", at: 1, ["tool_name": .string("Bash")]), .waitingForInput)
        XCTAssertEqual(ingest("UserPromptSubmit", at: 2), .working)
    }

    // MARK: Memory jobs

    func testMemoryJobIsRecognizedByItsOwnMarker() throws {
        func isInternal(_ meta: String, session id: String? = nil) throws -> Bool {
            let file = try transcript([#"{"type":"session_meta","payload":\#(meta)}"#, #"{"type":"turn_context","payload":{}}"#])
            return CodexTranscript.isInternalSession(["hook_event_name": .string("PreToolUse"),
                                                      "session_id": .string(id ?? session), "transcript_path": .string(file.path)])
        }
        XCTAssertTrue(try isInternal(#"{"id":"\#(session)","source":{"internal":"memory_consolidation"}}"#))
        XCTAssertTrue(try isInternal(#"{"id":"\#(session)","source":{"subagent":"memory_consolidation"}}"#))
        XCTAssertFalse(try isInternal(#"{"id":"\#(session)","source":{"internal":"memory_consolidation"}}"#, session: "other"))
        XCTAssertFalse(try isInternal(#"{"id":"\#(session)","source":"cli","note":"memory_consolidation"}"#))
        XCTAssertFalse(try isInternal(#"{"id":"\#(session)","source":"cli"}"#))
    }

    func testMemoryJobWithoutATranscriptNeedsItsFolderAndPrompt() throws {
        let v1 = "## Memory Writing Agent: Phase 2 (Consolidation)\n\nYou are a Memory Writing Agent."
        let v2 = "Consolidate the supplied rollout summaries\ninto `memory_summary.md` so another\nagent understands the user."
        let home = root.appendingPathComponent("codex home"), link = root.appendingPathComponent("link")
        for folder in ["memories", "memories_v2"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home)
        func isInternal(_ prompt: String, in cwd: String, home codexHome: URL? = nil, path: JSONValue = .null,
                        event: String = "UserPromptSubmit") -> Bool {
            CodexTranscript.isInternalSession(["hook_event_name": .string(event), "session_id": .string("s"), "cwd": .string(cwd),
                                               "transcript_path": path, "prompt": .string(prompt)], codexHome: codexHome ?? home)
        }
        let memories = home.path + "/memories"
        XCTAssertTrue(isInternal(v1, in: memories))
        XCTAssertTrue(isInternal(v1, in: memories + "/"))
        XCTAssertTrue(isInternal(v2, in: memories + "_v2"))
        XCTAssertTrue(isInternal(v1, in: memories, home: link), "Codex reports the resolved folder")
        XCTAssertFalse(isInternal("Tidy up my memories", in: memories))
        XCTAssertFalse(isInternal("Explain: " + v1, in: memories))
        XCTAssertFalse(isInternal(v1, in: "/Users/me/project/memories"), "a project folder of that name")
        XCTAssertFalse(isInternal(v2, in: memories))
        XCTAssertFalse(isInternal(v1, in: memories, path: .string("/x/rollout.jsonl")))
        XCTAssertFalse(isInternal(v1, in: memories, event: "Stop"))
    }

    func testSuggestionRequestNeedsTheExactFirstLineAndNoTranscript() {
        let line = "This is an app-generated request for a suggested next user message. The user did not write this message."
        func isInternal(_ prompt: String, path: JSONValue? = nil, event: String = "UserPromptSubmit") -> Bool {
            var payload: JSONObject = ["hook_event_name": .string(event), "session_id": .string("s"), "prompt": .string(prompt)]
            payload["transcript_path"] = path
            return CodexTranscript.isInternalSession(payload)
        }
        XCTAssertTrue(isInternal(line))
        XCTAssertTrue(isInternal(line + "\nContext", path: .null))
        XCTAssertFalse(isInternal(line, path: .string("/x/rollout.jsonl")))
        XCTAssertFalse(isInternal("Explain: " + line))
        XCTAssertFalse(isInternal(line, event: "Stop"))
    }

    // MARK: Approval log

    private func makeLog(_ name: String = "logs_2.sqlite", rows: [(seconds: Int, nanos: Int, thread: String, body: String)]) {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent(name).path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        var sql = "CREATE TABLE logs (id INTEGER PRIMARY KEY, ts INTEGER, ts_nanos INTEGER, thread_id TEXT, target TEXT, feedback_log_body TEXT);"
        for row in rows {
            sql += "INSERT INTO logs(ts,ts_nanos,thread_id,target,feedback_log_body) VALUES(\(row.seconds),\(row.nanos),"
                + "'\(row.thread)','codex_core::session::handlers','\(row.body)');"
        }
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK)
    }

    private func body(call: String = "call", turn: String = "turn", _ decision: String) -> String {
        #"op=ExecApproval { id: "\#(call)", turn_id: Some("\#(turn)"), decision: \#(decision) }"#
    }

    private let request = CodexApproval(statusKey: "codex:session:s", signature: "Bash", sessionID: "s", turnID: "turn",
                                        callID: "call", requestedAt: Date(timeIntervalSince1970: 100.5))

    func testReadsTheDecisionOfExactlyThisCall() {
        let log = CodexApprovalLog(home: root)
        XCTAssertTrue(log.decisions(for: [request]).isEmpty, "no log yet")
        for (decision, approved) in [("approved", true), ("approved_for_session", true), ("denied", false), ("abort", false)] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("logs_2.sqlite"))
            makeLog(rows: [(101, 250_000_000, "s", body(decision))])
            let found = log.decisions(for: [request])
            XCTAssertEqual(found.map(\.decision), [CodexDecision(approved: approved, decidedAt: Date(timeIntervalSince1970: 101.25))])
            XCTAssertEqual(found.map(\.approval), [request])
        }
    }

    func testUnrelatedOldOrUnknownDecisionsAreIgnored() {
        makeLog(rows: [(100, 499_000_000, "s", body("approved")), (101, 0, "other", body("approved")),
                       (101, 0, "s", body(call: "other", "approved")), (101, 0, "s", body(turn: "other", "approved")),
                       (101, 0, "s", body("maybe")), (101, 0, "s", "op=UserTurn { }")])
        XCTAssertTrue(CodexApprovalLog(home: root).decisions(for: [request]).isEmpty)
    }

    func testAChangedFormatReadsAsNoDecision() throws {
        try Data("not a database".utf8).write(to: root.appendingPathComponent("logs_3.sqlite"))
        XCTAssertTrue(CodexApprovalLog(home: root).decisions(for: [request]).isEmpty)
    }

    /// Regression: new rows sit in the write-ahead log, so another database could look newer than the one in use.
    func testTheDatabaseInUseIsTheOneWithTheNewestWrites() throws {
        makeLog("logs_1.sqlite", rows: [])
        makeLog("logs_2.sqlite", rows: [])
        let live = root.appendingPathComponent("logs_2.sqlite")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(live.path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, "PRAGMA journal_mode=WAL;", nil, nil, nil), SQLITE_OK)
        for (url, age) in [(live, 100.0), (root.appendingPathComponent("logs_1.sqlite"), 50)] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
        }
        let insert = "INSERT INTO logs(ts,ts_nanos,thread_id,target,feedback_log_body) VALUES"
            + "(101,0,'s','codex_core::session::handlers','\(body("approved"))');"
        XCTAssertEqual(sqlite3_exec(database, insert, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(CodexApprovalLog(home: root).decisions(for: [request]).count, 1)
    }

    func testLogDirectoryFollowsCodexsOverrides() {
        func home(_ environment: [String: String]) -> String {
            CodexApprovalLog(paths: SidePulsePaths(environment: environment, home: URL(fileURLWithPath: "/Users/t"))).home.path
        }
        XCTAssertEqual(home([:]), "/Users/t/.codex")
        XCTAssertEqual(home(["CODEX_HOME": "/c"]), "/c")
        XCTAssertEqual(home(["CODEX_HOME": "/c", "CODEX_SQLITE_HOME": "/q"]), "/q")
    }

    // MARK: Runtime

    private func options(_ world: RuntimeWorld, interval: TimeInterval = 0.05) -> RuntimeOptions {
        var options = world.options()
        options.codexApprovalLog = CodexApprovalLog(home: root)
        options.codexApprovalInterval = interval
        return options
    }

    private func openPrompt(at date: Date) -> [JSONObject] {
        [("PreToolUse", "call"), ("PermissionRequest", nil)].map { (event: String, call: String?) in
            var line: JSONObject = ["logged_at": .string(TimeFormat.iso8601Millis(date)), "hook_event_name": .string(event),
                                    "session_id": .string("s"), "turn_id": .string("turn"), "tool_name": .string("Bash"),
                                    "tool_input": .object(["command": .string("sleep 60")])]
            line["tool_use_id"] = call.map(JSONValue.string)
            return line
        }
    }

    /// Regression: a prompt open across a restart was never looked up again, even if it was answered meanwhile.
    func testAPromptOpenAcrossARestartIsStillLookedUp() throws {
        let world = RuntimeWorld()
        defer { world.tearDown() }
        let now = Date()
        try world.writeLog(provider: "codex", records: openPrompt(at: now))
        makeLog(rows: [(Int(now.timeIntervalSince1970) + 1, 0, "s", body("approved"))])
        let runtime = try world.startRuntime(options(world))
        XCTAssertTrue(runtimeWait { runtime.snapshot().aggregate.mode == .toolRunning })
    }

    /// Regression: a lookup still running when the runtime stopped changed its rows afterwards.
    func testALookupFinishingAfterStopChangesNothing() throws {
        let world = RuntimeWorld()
        defer { world.tearDown() }
        let now = Date()
        makeLog(rows: [(Int(now.timeIntervalSince1970) + 1, 0, "s", body("approved"))])
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("logs_2.sqlite").path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, "BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        let runtime = try world.startRuntime(options(world, interval: 0.005))
        for line in openPrompt(at: now) { runtime.ingest(provider: "codex", line: line) }
        usleep(25_000)
        runtime.stop()
        XCTAssertEqual(sqlite3_exec(database, "ROLLBACK;", nil, nil, nil), SQLITE_OK)
        usleep(150_000)
        XCTAssertEqual(runtime.snapshot().aggregate.mode, .waitingForInput)
    }

    func testRuntimeClearsAskOnceTheCommandIsApproved() throws {
        let world = RuntimeWorld()
        defer { world.tearDown() }
        let runtime = try world.startRuntime(options(world))
        let now = Date()
        for line in openPrompt(at: now) { runtime.ingest(provider: "codex", line: line) }
        XCTAssertEqual(runtime.snapshot().aggregate.mode, .waitingForInput)
        makeLog(rows: [(Int(now.timeIntervalSince1970) + 1, 0, "s", body("approved"))])
        XCTAssertTrue(runtimeWait { runtime.snapshot().aggregate.mode == .toolRunning })
    }
}
