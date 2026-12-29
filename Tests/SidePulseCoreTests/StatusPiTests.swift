import XCTest
@testable import SidePulseCore

/// Feeds what the extension sent in recorded Pi 1.12.0 runs (ids and paths shortened) through the hook runtime and the
/// status engine.
final class StatusPiTests: XCTestCase {
    private let t0 = TimeFormat.parse("2026-12-29T17:46:42Z")!
    private let session = "01a2c2b4-467a-7016-a5ca-32564d75bf77"
    private var key: String { "pi:session:\(session)" }

    private func run(_ steps: [(fields: String, key: String, mode: AgentMode)],
                     file: StaticString = #filePath, line: UInt = #line) -> StatusEngine {
        let engine = StatusEngine()
        for (index, step) in steps.enumerated() {
            let payload = #"{\#(step.fields),"session_id":"\#(session)","cwd":"/work/projA","agent_origin":"Pi"}"#
            engine.ingest(provider: "pi", line: HookRuntime.makeRecord(
                provider: .pi, payload: Data(payload.utf8), now: t0.addingTimeInterval(Double(index)), origin: nil))
            XCTAssertEqual(engine.statuses[step.key]?.mode, step.mode, "step \(index): \(step.fields)", file: file, line: line)
        }
        return engine
    }

    func testRecordedRunReachesEveryMode() throws {
        let engine = run([
            (#""hook_event_name":"SessionStart""#, key, .idleReady),
            (#""hook_event_name":"UserPromptSubmit","prompt":"Tidy the parser""#, key, .working),
            (#""hook_event_name":"PreToolUse","tool_name":"bash","tool_input":{"command":"rm -rf x"}"#, key, .toolRunning),
            (#""hook_event_name":"PermissionRequest","tool_name":"bash","message":"Pi is asking: Dangerous command""#, key, .waitingForInput),
            (#""hook_event_name":"PermissionResolved""#, key, .working),
            (#""hook_event_name":"PostToolUseFailure","tool_name":"bash""#, key, .blockedError),
            (#""hook_event_name":"PreCompact""#, key, .working),
            (#""hook_event_name":"Stop","last_assistant_message":"All tidy.""#, key, .completed),
            (#""hook_event_name":"UserPromptSubmit","prompt":"again""#, key, .working),
            (#""hook_event_name":"Interrupt""#, key, .idleReady),
            (#""hook_event_name":"UserPromptSubmit""#, key, .working),
            (#""hook_event_name":"StopFailure","error_details":"429: slow down""#, key, .blockedError),
        ])
        let row = try XCTUnwrap(engine.statuses[key])
        XCTAssertEqual(row.displayName, "projA: Tidy the parser (4d75bf77)")
        XCTAssertEqual(row.message, "429: slow down")
        XCTAssertEqual(row.origin, "Pi")
    }

    /// Aborting a run kills its subagents before they can report their own end.
    func testTheRunsEndClosesItsSubagents() {
        let one = #""agent_id":"01a2c2b5-4c13-7381-a6e6-269cf2b8df58""#, two = #""agent_id":"01a2c2b5-4c3d-7193-864b-08a21a952e20""#
        let first = "pi:agent:01a2c2b5-4c13-7381-a6e6-269cf2b8df58", second = "pi:agent:01a2c2b5-4c3d-7193-864b-08a21a952e20"
        let engine = run([
            (#""hook_event_name":"UserPromptSubmit","prompt":"look""#, key, .working),
            (#""hook_event_name":"SubagentStart",\#(one)"#, first, .working),
            (#""hook_event_name":"SubagentStart",\#(two)"#, second, .working),
            (#""hook_event_name":"SubagentStop",\#(one)"#, first, .completed),
            (#""hook_event_name":"Interrupt""#, second, .completed),
        ])
        XCTAssertEqual(engine.statuses[first]?.displayName, "projA: look (agent f2b8df58)")
        XCTAssertEqual(engine.statuses[second]?.displayName, "projA: look (agent 1a952e20)")
        XCTAssertEqual(engine.statuses[key]?.mode, .idleReady)
    }
}
