import XCTest
@testable import SidePulseCore

/// Questions, plan reviews, compaction and dismissed sessions; the Codex sequences are upstream's recordings of
/// Codex CLI 0.164.0 (tests/fixtures/codex-*.json in the Python project).
final class StatusQuestionTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    private var engine = StatusEngine()
    private var clock = 0.0

    override func setUp() {
        super.setUp()
        engine = StatusEngine()
        clock = 0
    }

    /// Runs a payload through the hook record, as the runtime receives it, one second after the last one.
    @discardableResult
    private func send(_ provider: HookProvider, _ event: String, _ fields: JSONObject = [:], session: String = "s") -> AgentMode? {
        var payload: JSONObject = ["hook_event_name": .string(event), "session_id": .string(session)]
        for (key, value) in fields { payload[key] = value }
        clock += 1
        let record = HookRuntime.makeRecord(provider: provider, payload: Data(JSONValue.object(payload).serialized().utf8),
                                            now: t0.addingTimeInterval(clock), origin: nil,
                                            codexHome: URL(fileURLWithPath: "/Users/me/.codex"))
        engine.ingest(provider: provider.rawValue, line: record)
        return mode(provider, session)
    }

    private func mode(_ provider: HookProvider, _ session: String = "s") -> AgentMode? {
        engine.statuses["\(provider.rawValue):session:\(session)"]?.mode
    }

    private func tool(_ name: String, command: String? = nil, call: String? = nil, turn: String? = nil) -> JSONObject {
        var fields: JSONObject = ["tool_name": .string(name)]
        if let command { fields["tool_input"] = .object(["command": .string(command)]) }
        if let call { fields["tool_use_id"] = .string(call) }
        if let turn { fields["turn_id"] = .string(turn) }
        return fields
    }

    // MARK: Claude

    func testClaudeQuestionStaysUpWhileOtherToolsRun() {
        let question = tool("AskUserQuestion")
        XCTAssertEqual(send(.claude, "PreToolUse", question), .waitingForInput)
        XCTAssertEqual(send(.claude, "PermissionRequest", question), .waitingForInput)
        XCTAssertEqual(send(.claude, "Notification", ["notification_type": .string("permission_prompt")]), .waitingForInput)
        XCTAssertEqual(send(.claude, "PreToolUse", tool("Bash")), .waitingForInput)
        XCTAssertEqual(send(.claude, "PostToolUse", tool("Bash")), .waitingForInput)
        XCTAssertEqual(send(.claude, "PostToolUse", question), .working)
        XCTAssertEqual(send(.claude, "PreToolUse", tool("Bash")), .toolRunning)
    }

    func testClaudeQuestionIsReleasedByItsAnswerOrTheTurn() {
        let question = tool("AskUserQuestion")
        for (event, fields, expected) in [
            ("PostToolUse", question, AgentMode.working), ("PostToolUseFailure", question, .blockedError),
            ("PostToolUseFailure", tool("Bash"), .blockedError), ("UserPromptSubmit", [:], .working),
            ("Stop", [:], .completed), ("Interrupt", [:], .idleReady), ("SessionEnd", [:], .completed),
        ] {
            engine = StatusEngine()
            send(.claude, "PreToolUse", question)
            XCTAssertEqual(send(.claude, event, fields), expected, event)
        }
    }

    /// Regression: answering a question showed Working while a command still waited for approval.
    func testAnsweringAQuestionBringsBackAnOpenCommandPrompt() {
        for (provider, name) in [(HookProvider.claude, "AskUserQuestion"), (.codex, "request_user_input")] {
            for questionFirst in [true, false] {
                engine = StatusEngine()
                let command = tool("Bash", command: "rm -rf build")
                if questionFirst { send(provider, "PreToolUse", tool(name)) }
                send(provider, "PreToolUse", command)
                send(provider, "PermissionRequest", command)
                if !questionFirst { send(provider, "PreToolUse", tool(name)) }
                XCTAssertEqual(send(provider, "PostToolUse", tool(name)), .waitingForInput, "\(name) first: \(questionFirst)")
                let row = engine.statuses["\(provider.rawValue):session:s"]
                XCTAssertEqual([row?.eventName, row?.toolName], ["PermissionRequest", "Bash"])
                XCTAssertEqual(send(provider, "PostToolUse", command), .working)
            }
        }
    }

    func testAntigravityQuestionStaysUpUntilTheModelRunsAgain() {
        func send(_ event: String, _ tool: String = "") -> AgentMode? {
            clock += 1
            let payload = #"{"conversationId":"s","toolCall":{"name":"\#(tool)"}}"#
            engine.ingest(provider: "antigravity", line: HookRuntime.makeRecord(
                provider: .antigravity, event: event, payload: Data(payload.utf8), now: t0.addingTimeInterval(clock), origin: nil))
            return mode(.antigravity)
        }
        XCTAssertEqual(send("PreToolUse", "ask_question"), .waitingForInput)
        XCTAssertEqual(send("PreToolUse", "run_command"), .waitingForInput)
        XCTAssertEqual(send("PostToolUse", "run_command"), .waitingForInput)
        XCTAssertEqual(send("PostToolUse", "ask_question"), .working)
        XCTAssertEqual(send("PreToolUse", "ask_question"), .waitingForInput)
        XCTAssertEqual(send("PreInvocation"), .working, "a dismissed question must not stick")
    }

    /// Regression: `/compact` in an idle session showed Working until the idle timeout.
    func testClaudeCompactionStartsNoTurn() {
        send(.claude, "UserPromptSubmit")
        send(.claude, "Stop")
        XCTAssertEqual(send(.claude, "PreCompact"), .completed)
        XCTAssertEqual(send(.claude, "PostCompact"), .completed)
        XCTAssertNil(send(.claude, "PostCompact", session: "new"))
        XCTAssertEqual(send(.codex, "PreCompact"), .working)
        XCTAssertEqual(send(.opencode, "PostCompact"), .working)
    }

    // MARK: Codex questions

    func testRecordedCodexQuestion() {
        let question = tool("request_user_input_async")
        var accepted = question
        accepted["tool_response"] = .string(#"{"accepted":true}"#)
        var slept = tool("clocksleep")
        slept["tool_response"] = .string("Wall time: 60.0044 seconds\nSleep completed.")
        for (index, (event, fields, expected)) in [
            ("SessionStart", [:], AgentMode.idleReady), ("UserPromptSubmit", ["prompt": .string("run it")], .working),
            ("PreToolUse", tool("Bash", command: "sleep 5"), .toolRunning), ("PostToolUse", tool("Bash", command: "sleep 5"), .working),
            ("Stop", ["last_assistant_message": .string("The task is complete.")], .completed),
            ("UserPromptSubmit", ["prompt": .string("ask me")], .working),
            ("PreToolUse", question, .waitingForInput), ("PostToolUse", accepted, .waitingForInput),
            ("PreToolUse", tool("clocksleep"), .waitingForInput), ("PostToolUse", slept, .waitingForInput),
            ("UserPromptSubmit", ["prompt": .string("red")], .working), ("Stop", [:], .completed),
        ].enumerated() {
            XCTAssertEqual(send(.codex, event, fields), expected, "step \(index): \(event)")
        }
    }

    func testCodexQuestionToolVariants() {
        for name in ["request_user_input", "functions.request_user_input"] {
            XCTAssertEqual(send(.codex, "PreToolUse", tool(name)), .waitingForInput, name)
            XCTAssertEqual(send(.codex, "PermissionRequest", tool("Bash")), .waitingForInput, name)
            XCTAssertEqual(send(.codex, "PostToolUse", tool(name)), .working, name)
        }
        var response = tool("functions.request_user_input_async")
        for (value, expected) in [(JSONValue.object(["accepted": .bool(true)]), AgentMode.waitingForInput),
                                  (.object(["accepted": .bool(false)]), .working), (.string("not json"), .working)] {
            send(.codex, "PreToolUse", tool("functions.request_user_input_async"))
            response["tool_response"] = value
            XCTAssertEqual(send(.codex, "PostToolUse", response), expected, value.serialized())
        }
    }

    func testCodexToolFailuresKeepWorking() {
        for response in [JSONValue.object(["exit_code": .number("1")]), .object(["success": .bool(false)]),
                         .object(["interrupted": .bool(true)]), .string("Traceback (most recent call last)")] {
            var fields = tool("Bash")
            fields["tool_response"] = response
            XCTAssertEqual(send(.codex, "PostToolUse", fields), .working, response.serialized())
            XCTAssertEqual(send(.claude, "PostToolUse", fields), .blockedError, response.serialized())
        }
        XCTAssertEqual(send(.codex, "PostToolUseFailure", tool("Bash")), .working)
        XCTAssertEqual(send(.codex, "StopFailure"), .blockedError)
    }

    // MARK: Codex approvals

    private func approval(command: String = "sleep 60", call: String = "call") -> [JSONObject] {
        [tool("Bash", command: command, call: call, turn: "turn"), tool("Bash", command: command, turn: "turn")]
    }

    func testApprovedCommandLeavesAskBeforeItFinishes() throws {
        for (approved, expected) in [(true, AgentMode.toolRunning), (false, .working)] {
            engine = StatusEngine()
            send(.codex, "PreToolUse", approval()[0])
            XCTAssertEqual(send(.codex, "PermissionRequest", approval()[1]), .waitingForInput)
            let waiting = try XCTUnwrap(engine.codexApprovals.first)
            XCTAssertEqual([waiting.sessionID, waiting.turnID, waiting.callID], ["s", "turn", "call"])
            let decided = t0.addingTimeInterval(clock + 0.25)
            let row = engine.resolve(waiting, CodexDecision(approved: approved, decidedAt: decided))
            XCTAssertEqual(row?.mode, expected)
            XCTAssertEqual(row?.eventName, "PermissionResolved")
            XCTAssertEqual(row?.updatedAt, decided, "an event logged after the decision must not count as late")
            XCTAssertEqual(engine.codexApprovals, [])
            XCTAssertNil(engine.resolve(waiting, CodexDecision(approved: approved, decidedAt: decided)))
            XCTAssertEqual(send(.codex, "PostToolUse", approval()[0]), .working)
        }
    }

    func testParallelPromptsLeaveAskTogether() throws {
        for call in ["one", "two"] { send(.codex, "PreToolUse", approval(command: call, call: call)[0]) }
        for call in ["one", "two"] { send(.codex, "PermissionRequest", approval(command: call)[1]) }
        let waiting = engine.codexApprovals
        XCTAssertEqual(waiting.map(\.callID), ["one", "two"])
        let decision = CodexDecision(approved: true, decidedAt: t0.addingTimeInterval(clock))
        XCTAssertNil(engine.resolve(waiting[1], decision))
        XCTAssertEqual(mode(.codex), .waitingForInput, "the first prompt is still open")
        XCTAssertEqual(engine.resolve(waiting[0], decision)?.mode, .toolRunning)
    }

    /// Regression: only a prompt that came after the command's kept the row on Ask.
    func testAPromptWithoutACommandKeepsAsk() {
        for patchFirst in [true, false] {
            engine = StatusEngine()
            if patchFirst { send(.codex, "PermissionRequest", tool("apply_patch")) }
            send(.codex, "PreToolUse", approval()[0])
            send(.codex, "PermissionRequest", approval()[1])
            if !patchFirst { send(.codex, "PermissionRequest", tool("apply_patch")) }
            engine.resolve(engine.codexApprovals[0], CodexDecision(approved: true, decidedAt: t0.addingTimeInterval(clock)))
            XCTAssertEqual(mode(.codex), .waitingForInput, "patch first: \(patchFirst)")
        }
        engine = StatusEngine()
        send(.codex, "PermissionRequest", tool("apply_patch"))
        send(.codex, "PostToolUse", tool("apply_patch"))
        send(.codex, "PreToolUse", approval()[0])
        send(.codex, "PermissionRequest", approval()[1])
        XCTAssertNotNil(engine.resolve(engine.codexApprovals[0], CodexDecision(approved: true, decidedAt: t0)))
    }

    /// Regression: a denied call was never closed, so a retry of the same command counted as ambiguous.
    func testADeniedCommandCanBeAskedAgain() {
        send(.codex, "PreToolUse", approval(call: "one")[0])
        send(.codex, "PermissionRequest", approval()[1])
        engine.resolve(engine.codexApprovals[0], CodexDecision(approved: false, decidedAt: t0.addingTimeInterval(clock)))
        send(.codex, "PreToolUse", approval(call: "two")[0])
        send(.codex, "PermissionRequest", approval()[1])
        XCTAssertEqual(engine.codexApprovals.map(\.callID), ["two"])
    }

    func testUnmatchedPromptsAreLeftToTheHooks() {
        send(.codex, "PermissionRequest", approval()[1])
        XCTAssertEqual(engine.codexApprovals, [], "no PreToolUse named the call")
        for call in ["one", "two"] { send(.codex, "PreToolUse", approval(call: call)[0]) }
        send(.codex, "PermissionRequest", approval()[1])
        XCTAssertEqual(engine.codexApprovals, [], "two calls run the same command")
        send(.claude, "PreToolUse", approval()[0])
        send(.claude, "PermissionRequest", approval()[1])
        XCTAssertEqual(engine.codexApprovals, [])
    }

    func testLaterEventsWinOverADecision() throws {
        let decision = CodexDecision(approved: true, decidedAt: t0)
        for (event, fields, expected) in [
            ("Stop", [:], AgentMode.completed), ("Interrupt", [:], .idleReady), ("PostToolUse", approval()[0], .working),
            ("PreToolUse", tool("request_user_input_async"), .waitingForInput),
            // This prompt names no command, so nothing can tell when it is answered.
            ("PermissionRequest", tool("apply_patch"), .waitingForInput),
        ] {
            engine = StatusEngine()
            send(.codex, "PreToolUse", approval()[0])
            send(.codex, "PermissionRequest", approval()[1])
            let waiting = try XCTUnwrap(engine.codexApprovals.first)
            let settled = send(.codex, event, fields)
            XCTAssertNil(engine.resolve(waiting, decision), event)
            XCTAssertEqual(mode(.codex), settled, event)
            XCTAssertEqual(settled, expected, event)
        }
    }

    /// Claude opens the session again after a compaction, which must not make it look unused.
    func testQuittingAfterACompactionStillCompletesTheSession() {
        for event in ["SessionStart", "UserPromptSubmit", "Stop", "PreCompact"] { send(.claude, event) }
        XCTAssertEqual(send(.claude, "SessionStart", ["source": .string("compact")]), .idleReady)
        XCTAssertEqual(send(.claude, "SessionEnd"), .completed)

        for event in ["SessionStart", "SessionEnd"] { send(.claude, event, ["source": .string("resume")]) }
        XCTAssertNil(mode(.claude))
    }

    // MARK: Internal Codex sessions

    func testInternalSessionLosesItsRowsAndStaysHidden() {
        send(.codex, "SessionStart")
        send(.codex, "UserPromptSubmit", session: "mine")
        XCTAssertNil(send(.codex, "UserPromptSubmit", ["transcript_path": .null, "prompt": .string(
            "This is an app-generated request for a suggested next user message. The user did not write this message.\nHi")]))
        XCTAssertNil(send(.codex, "Stop"))
        XCTAssertEqual(Array(engine.statuses.keys), ["codex:session:mine"])
        XCTAssertEqual(Array(engine.knownInternalSessions.keys), ["s"])

        let live = StatusEngine()
        live.load([AgentStatus(provider: "codex", agentID: "codex:session:s", displayName: "Codex session s", mode: .working,
                               updatedAt: t0, eventName: "PreToolUse", sessionID: "s")])
        let recovery = LogRecovery(statuses: [], pendingPermissions: [:], internalSessions: engine.knownInternalSessions)
        XCTAssertTrue(live.reconcile(with: recovery))
        XCTAssertEqual(live.statuses, [:])
        live.prune(now: t0.addingTimeInterval(1_000_000))
        XCTAssertEqual(live.knownInternalSessions, [:])
    }

    /// Regression (upstream issue 112): these jobs send no Stop, so the row stayed on Working until the idle timeout.
    func testMemoryJobWithoutATranscriptGetsNoRow() {
        let prompt = "## Memory Writing Agent: Phase 2 (Consolidation)\n\nYou are a Memory Writing Agent."
        let steps: [(String, JSONObject)] = [
            ("SessionStart", [:]), ("UserPromptSubmit", ["prompt": .string(prompt)]),
            ("PreToolUse", ["tool_name": .string("Bash")]), ("PostToolUse", ["tool_name": .string("Bash")]),
        ]
        for (event, fields) in steps {
            var payload = fields
            payload["transcript_path"] = .null
            payload["cwd"] = .string("/Users/me/.codex/memories")
            send(.codex, event, payload)
        }
        XCTAssertEqual(engine.statuses, [:])
    }

    // MARK: Acknowledging

    private func acknowledge(_ key: String, after seconds: TimeInterval = 5) throws -> Bool {
        engine.acknowledge(try XCTUnwrap(engine.statuses[key]), now: t0.addingTimeInterval(clock + seconds))
    }

    func testAcknowledgedSessionIsIdleUntilItsNextEvent() throws {
        send(.claude, "UserPromptSubmit")
        send(.claude, "SubagentStop", ["agent_id": .string("a1")])
        send(.claude, "Stop", ["last_assistant_message": .string("done")])
        let shown = try XCTUnwrap(engine.statuses["claude:session:s"])
        XCTAssertTrue(try acknowledge("claude:session:s"))
        let now = t0.addingTimeInterval(clock + 6)
        let snapshot = engine.snapshot(now: now)
        XCTAssertEqual(snapshot.aggregate.mode, .idleReady)
        let rows = SessionRows.rows(snapshot: snapshot, retention: 3600)
        XCTAssertEqual(rows.map(\.displayState), [.idle], "it stays listed, and its finished subagent does not bring Done back")
        XCTAssertFalse(rows[0].canAcknowledge)
        XCTAssertNil(rows[0].status.message)
        XCTAssertFalse(engine.acknowledge(shown, now: now), "it is no longer Done")

        XCTAssertEqual(send(.claude, "Notification", ["notification_type": .string("permission_prompt")]), .idleReady)
        let restored = AgentStatus.fromJSON(engine.statuses["claude:session:s"]!.toJSON(now: now))
        XCTAssertEqual(restored?.acknowledged, true)
        XCTAssertFalse(engine.reconcile(with: [shown]), "the log still says Done")
        XCTAssertEqual(send(.claude, "UserPromptSubmit"), .working)
        XCTAssertEqual(engine.statuses["claude:session:s"]?.acknowledged, false)
    }

    func testOnlyAFinishedUnchangedRowIsAcknowledged() throws {
        send(.claude, "UserPromptSubmit")
        XCTAssertFalse(try acknowledge("claude:session:s"))
        let stale = try XCTUnwrap(engine.statuses["claude:session:s"])
        send(.claude, "Stop")
        XCTAssertFalse(engine.acknowledge(stale, now: t0.addingTimeInterval(clock)))
        // A PostToolUse row reads as Done after two minutes.
        send(.claude, "PostToolUse", tool("Bash"))
        XCTAssertFalse(try acknowledge("claude:session:s"))
        XCTAssertTrue(try acknowledge("claude:session:s", after: 121))
    }

    func testOnlyRecentlyFinishedRowsOfferAcknowledging() {
        func row(_ mode: AgentMode, age: TimeInterval) -> SessionRow {
            SessionRows.rows(for: [AgentStatus(provider: "claude", agentID: "claude:session:s", displayName: "x", mode: mode,
                                               updatedAt: t0, eventName: "Stop", sessionID: "s")],
                             now: t0.addingTimeInterval(age), projectName: { _ in nil })[0]
        }
        XCTAssertTrue(row(.completed, age: 1200).canAcknowledge)
        XCTAssertFalse(row(.completed, age: 1201).canAcknowledge, "the LEDs no longer show it")
        XCTAssertFalse(row(.working, age: 1).canAcknowledge)
    }

    // MARK: OpenCode

    func testOpenCodeRenameKeepsTheState() {
        send(.opencode, "UserPromptSubmit", ["prompt": .string("first prompt"), "cwd": .string("/work/projA")])
        send(.opencode, "PreToolUse", tool("shell"))
        let before = engine.statuses["opencode:session:s"]!
        XCTAssertEqual(before.displayName, "projA: first prompt (s)")
        XCTAssertEqual(send(.opencode, "SessionRenamed", ["session_title": .string("Fix the parser")]), .toolRunning)
        let after = engine.statuses["opencode:session:s"]!
        XCTAssertEqual(after.displayName, "projA: Fix the parser (s)")
        XCTAssertEqual(after.updatedAt, before.updatedAt)
        send(.opencode, "UserPromptSubmit", ["prompt": .string("another prompt")])
        XCTAssertEqual(engine.statuses["opencode:session:s"]?.displayName, "projA: Fix the parser (s)")
        XCTAssertNil(send(.opencode, "SessionRenamed", ["session_title": .string("x")], session: "unknown"))
    }

    func testOpenCodeAnswerReleasesAsk() {
        send(.opencode, "PermissionRequest", tool("shell", command: "rm -rf build"))
        XCTAssertEqual(send(.opencode, "PreToolUse", tool("read")), .waitingForInput)
        XCTAssertEqual(send(.opencode, "PermissionResolved"), .working)
        XCTAssertEqual(engine.pendingPermissions, [:])
    }
}
