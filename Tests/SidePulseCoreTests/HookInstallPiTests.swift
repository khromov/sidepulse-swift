import Foundation
import XCTest
@testable import SidePulseCore

final class HookInstallPiTests: XCTestCase {
    typealias T = HookInstallTestData

    func testAgentDirFollowsPisOwnOverride() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        func file(_ environment: [String: String]) -> String {
            SidePulsePaths(environment: environment, home: home).piExtensionFile.path
        }
        XCTAssertEqual(file([:]), "/Users/tester/.pi/agent/extensions/sidepulse.js")
        XCTAssertEqual(file(["PI_CODING_AGENT_DIR": ""]), "/Users/tester/.pi/agent/extensions/sidepulse.js")
        XCTAssertEqual(file(["PI_CODING_AGENT_DIR": "/y/pi/"]), "/y/pi/extensions/sidepulse.js")
    }

    func testInstallReinstallAndUninstall() throws {
        let box = try HookInstallSandbox()
        let file = box.paths.piExtensionFile
        let cli = "/Users/o'brien \"q\"/sidepulse"
        XCTAssertTrue(try PiExtensionInstaller.install(paths: box.paths, cliPath: cli, dryRun: true).changed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "a dry run writes nothing")
        let result = try HookInstaller.perform(.install, provider: .pi, paths: box.paths, cliPath: cli)
        XCTAssertEqual(result, InstallResult(provider: .pi, configPath: file, changed: true, dryRun: false))
        let text = try box.read(file)
        XCTAssertTrue(text.hasPrefix("// Managed by SidePulse: `sidepulse install pi` rewrites this file"))
        XCTAssertTrue(text.contains("\n// sidepulse hook-log --provider pi\n"))
        XCTAssertTrue(text.contains(#"const HOOK = ["hook-log", "--provider", "pi"]"#))
        XCTAssertEqual(PiExtensionInstaller.cliPath(in: text), cli)
        XCTAssertEqual(PiExtensionInstaller.installedEvents(in: text), HookProvider.pi.events)
        XCTAssertFalse(OpenCodePluginInstaller.isSidePulsePlugin(text))
        XCTAssertFalse(try PiExtensionInstaller.install(paths: box.paths, cliPath: cli, dryRun: false).changed)

        let moved = try PiExtensionInstaller.install(paths: box.paths, cliPath: T.cli, dryRun: false)
        XCTAssertEqual(try box.read(try XCTUnwrap(moved.backupPath)), text)
        XCTAssertFalse(try XCTUnwrap(moved.backupPath).path.hasSuffix(".js"), "Pi would load a backup named .js")

        XCTAssertTrue(try HookInstaller.perform(.uninstall, provider: .pi, paths: box.paths, cliPath: nil).changed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(try PiExtensionInstaller.uninstall(paths: box.paths, dryRun: false).changed)
    }

    func testAForeignExtensionWithOurNameIsNeverTouched() throws {
        let box = try HookInstallSandbox()
        let file = box.paths.piExtensionFile
        let foreign = "// sidepulse hook-log --provider opencode\nexport default function (pi) {}\n"
        try box.write(foreign, to: file)
        XCTAssertThrowsError(try PiExtensionInstaller.install(paths: box.paths, cliPath: T.cli, dryRun: false)) { error in
            XCTAssertEqual(error as? HookInstallError, .notOurs(path: file.path))
        }
        XCTAssertFalse(try PiExtensionInstaller.uninstall(paths: box.paths, dryRun: false).changed)
        XCTAssertEqual(try box.read(file), foreign)
        XCTAssertEqual(HookDoctor.inspect(paths: box.paths, provider: .pi).error,
                       "not written by SidePulse; move it away, then run 'sidepulse install pi'")
    }

    func testDoctorReportsAnOutdatedExtension() throws {
        let box = try HookInstallSandbox()
        let cli = try box.makeBundledCLI()
        try box.write(PiExtensionInstaller.source(cliPath: cli) + "\n", to: box.paths.piExtensionFile)
        let info = HookDoctor.inspect(paths: box.paths, provider: .pi)
        XCTAssertEqual(info.error, "written by another SidePulse version; run 'sidepulse install pi' to update it")
        XCTAssertTrue(info.agentDetected)
        XCTAssertFalse(info.fullyInstalled)
        _ = try PiExtensionInstaller.install(paths: box.paths, cliPath: cli, dryRun: false)
        XCTAssertTrue(HookDoctor.inspect(paths: box.paths, provider: .pi).fullyInstalled)
    }

    func testAnOldPiIsReportedByInstallAndDoctor() throws {
        let box = try HookInstallSandbox()
        let binary = box.home.appendingPathComponent(".pi/agent/bin/pi")
        let cli = try box.makeBundledCLI()
        let problem = "Pi 1.0.9 does not report every state to the SidePulse extension; update to Pi 1.1.0 or later"
        try box.makeAgentBinary(at: binary, version: "1.0.9")
        XCTAssertEqual(try PiExtensionInstaller.install(paths: box.paths, cliPath: cli, dryRun: false).notes, [problem])
        XCTAssertEqual(HookDoctor.inspect(paths: box.paths, provider: .pi, checkVersions: true).error, problem)
        for version in ["1.1.0", "1.12.0", "1.100.0"] {
            try box.makeAgentBinary(at: binary, version: version)
            XCTAssertNil(PiExtensionInstaller.versionProblem(paths: box.paths), version)
        }

        try box.makeAgentBinary(at: box.root.appendingPathComponent("pi/bin/pi"), version: "1.0.9")
        let moved = SidePulsePaths(environment: ["PI_CODING_AGENT_DIR": box.root.appendingPathComponent("pi").path], home: box.home)
        XCTAssertEqual(PiExtensionInstaller.versionProblem(paths: moved), problem, "Pi installs into its agent directory")
    }

    // MARK: The extension script

    func testExtensionTurnsPiEventsIntoHookRecords() throws {
        let long = String(repeating: "x", count: 9000)
        try check([
            #"["session_start",{"reason":"startup"}]"#,
            #"["input",{"text":"/skill:tidy the parser"}]"#,
            #"["before_agent_start",{"prompt":"<skill>expanded</skill>"}]"#,
            #"["agent_start"]"#,
            #"["message_end",null]"#,
            #"["message_end",{"message":{"role":"user","content":"hi"}}]"#,
            #"["tool_execution_start",{"toolCallId":"1","toolName":"bash","args":{"command":"swift test"}}]"#,
            #"["tool_execution_start",{"toolCallId":"1/1","parentToolCallId":"1","toolName":"read","args":{}}]"#,
            #"["tool_execution_end",{"toolCallId":"1/1","parentToolCallId":"1","toolName":"read","isError":false}]"#,
            #"["tool_execution_end",{"toolCallId":"1","toolName":"bash","isError":true}]"#,
            #"["tool_execution_start",{"toolCallId":"2","toolName":"write","args":{"path":"a","content":"\#(long)"}}]"#,
            #"["tool_execution_start",{"toolCallId":"3","toolName":"read","args":null}]"#,
            #"["tool_execution_end",{"toolCallId":"3","toolName":"read","isError":false}]"#,
            #"["tool_execution_end",{"toolCallId":"2","toolName":"write","isError":false}]"#,
            #"["agent_end",{"messages":[]}]"#,
            #"["agent_start"]"#,
            #"["message_end",{"message":{"role":"assistant","stopReason":"stop","content":[{"type":"thinking","thinking":"hm"},{"type":"text","text":"Done."},{"type":"text","text":"Bye."}]}}]"#,
            #"["agent_settled",{"aborted":false}]"#,
            #"["session_info_changed",{"name":"Parser"},{"name":"Parser"}]"#,
            #"["session_info_changed",{}]"#,
            #"["before_agent_start",{"prompt":"\#(long)"},{"name":"Parser"}]"#,
            #"["agent_start",{},{"name":"Parser"}]"#,
            #"["message_end",{"message":{"role":"assistant","stopReason":"error","errorMessage":"429: slow down","content":[]}}]"#,
            #"["agent_settled",{"aborted":false}]"#,
            #"["agent_start"]"#,
            #"["agent_settled",{"aborted":true}]"#,
            #"["session_shutdown",{"reason":"quit"}]"#,
        ], [
            #"{"hook_event_name":"SessionStart","session_id":"A","cwd":"/work/projA"}"#,
            #"{"hook_event_name":"UserPromptSubmit","session_id":"A","cwd":"/work/projA","prompt":"/skill:tidy the parser"}"#,
            #"{"hook_event_name":"PreToolUse","session_id":"A","cwd":"/work/projA","tool_name":"bash","tool_input":{"command":"swift test"}}"#,
            #"{"hook_event_name":"PostToolUseFailure","session_id":"A","cwd":"/work/projA","tool_name":"bash"}"#,
            #"{"hook_event_name":"PreToolUse","session_id":"A","cwd":"/work/projA","tool_name":"write"}"#,
            #"{"hook_event_name":"PreToolUse","session_id":"A","cwd":"/work/projA","tool_name":"read"}"#,
            #"{"hook_event_name":"PostToolUse","session_id":"A","cwd":"/work/projA","tool_name":"write"}"#,
            #"{"hook_event_name":"Stop","session_id":"A","cwd":"/work/projA","last_assistant_message":"Done.\n\nBye."}"#,
            #"{"hook_event_name":"SessionRenamed","session_id":"A","cwd":"/work/projA","session_title":"Parser"}"#,
            #"{"hook_event_name":"UserPromptSubmit","session_id":"A","cwd":"/work/projA","session_title":"Parser","prompt":"\#(long.prefix(8000))"}"#,
            #"{"hook_event_name":"StopFailure","session_id":"A","cwd":"/work/projA","error_details":"429: slow down"}"#,
            #"{"hook_event_name":"UserPromptSubmit","session_id":"A","cwd":"/work/projA","prompt":"\#(long.prefix(8000))"}"#,
            #"{"hook_event_name":"Interrupt","session_id":"A","cwd":"/work/projA"}"#,
        ])
    }

    func testDialogsAskOnlyDuringARun() throws {
        try check([
            #"["ui_prompt_start",{"kind":"select","title":"Pick a theme"}]"#,
            #"["ui_prompt_end",{"kind":"select"}]"#,
            #"["agent_start"]"#,
            #"["tool_execution_start",{"toolCallId":"1","toolName":"read","args":{}}]"#,
            #"["tool_execution_start",{"toolCallId":"2","toolName":"bash","args":{"command":"rm -rf x"}}]"#,
            #"["ui_prompt_start",{"kind":"confirm","title":"Dangerous command:\n\n  rm -rf x"}]"#,
            #"["tool_execution_end",{"toolCallId":"1","toolName":"read","isError":false}]"#,
            #"["tool_execution_start",{"toolCallId":"3","toolName":"grep","args":{}}]"#,
            #"["ui_prompt_end",{"kind":"confirm"}]"#,
            #"["ui_prompt_start",{"kind":"custom"}]"#,
            #"["agent_settled",{"aborted":true}]"#,
            #"["ui_prompt_end",{"kind":"custom"}]"#,
        ], [
            #"{"hook_event_name":"UserPromptSubmit","session_id":"A","cwd":"/work/projA"}"#,
            #"{"hook_event_name":"PreToolUse","session_id":"A","cwd":"/work/projA","tool_name":"read"}"#,
            #"{"hook_event_name":"PreToolUse","session_id":"A","cwd":"/work/projA","tool_name":"bash","tool_input":{"command":"rm -rf x"}}"#,
            #"{"hook_event_name":"PermissionRequest","session_id":"A","cwd":"/work/projA","tool_name":"bash","message":"Pi is asking: Dangerous command:"}"#,
            #"{"hook_event_name":"PermissionResolved","session_id":"A","cwd":"/work/projA"}"#,
            #"{"hook_event_name":"PermissionRequest","session_id":"A","cwd":"/work/projA","tool_name":"grep","message":"Pi is asking a question"}"#,
            #"{"hook_event_name":"Interrupt","session_id":"A","cwd":"/work/projA"}"#,
        ])
    }

    /// Regression: a dialog that holds up a run's start was taken for one from an idle command, so the row stayed Idle.
    func testDialogsAtTheStartOfARunAsk() throws {
        let busy = #"{"idle":false}"#
        try check([
            #"["input",{"text":"go"}]"#,
            #"["ui_prompt_start",{"kind":"confirm","title":"May it run?"},\#(busy)]"#,
            #"["ui_prompt_end",{"kind":"confirm"},\#(busy)]"#,
            #"["before_agent_start",{"prompt":"go"}]"#,
            #"["agent_start"]"#,
            #"["agent_settled",{"aborted":false}]"#,
            // `/tree` and `/compact` are not idle either, and a refused one reports no end.
            #"["ui_prompt_start",{"kind":"confirm","title":"Leave this branch?"},\#(busy)]"#,
            #"["ui_prompt_end",{"kind":"confirm"},\#(busy)]"#,
        ], [
            #"{"hook_event_name":"PermissionRequest","session_id":"A","cwd":"/work/projA","message":"Pi is asking: May it run?"}"#,
            #"{"hook_event_name":"PermissionResolved","session_id":"A","cwd":"/work/projA"}"#,
            #"{"hook_event_name":"UserPromptSubmit","session_id":"A","cwd":"/work/projA","prompt":"go"}"#,
            #"{"hook_event_name":"Stop","session_id":"A","cwd":"/work/projA","last_assistant_message":""}"#,
        ])
    }

    /// Regression: Ctrl-C ends `pi -p` without any event, which left the row on Working until the idle timeout.
    func testCtrlCReportsTheOpenRun() throws {
        let start = [#"["session_start",{"reason":"startup"},{"mode":"print"}]"#, #"["agent_start"]"#]
        func names(_ steps: [String]) throws -> [String] {
            try records(try HookInstallSandbox(), steps + [#"["SIGINT"]"#], environment: ["PI_CODING_AGENT": "true"], status: SIGINT)
                .map { try XCTUnwrap(JSONValue.parse($0)["hook_event_name"]?.stringValue) }
        }
        XCTAssertEqual(try names(start).last, "Interrupt")
        XCTAssertEqual(try names(start + [#"["agent_settled",{"aborted":false}]"#]).last, "Stop")
    }

    func testCompactionEndsTheRowItStarted() throws {
        try check([
            #"["session_compact_failed",{"reason":"manual","errorMessage":"Nothing to compact"}]"#,
            #"["session_before_compact",{"reason":"manual"}]"#,
            #"["session_compact",{"reason":"manual"}]"#,
            #"["session_before_compact",{"reason":"manual"}]"#,
            #"["session_compact_failed",{"reason":"manual","aborted":true}]"#,
            #"["session_before_compact",{"reason":"manual"}]"#,
            #"["session_compact_failed",{"reason":"manual","aborted":false,"errorMessage":"No model"}]"#,
            #"["session_before_compact",{"reason":"threshold"}]"#,
            #"["session_compact",{"reason":"threshold"}]"#,
            #"["agent_start"]"#,
            #"["session_before_compact",{"reason":"overflow"}]"#,
            #"["session_compact_failed",{"reason":"overflow","aborted":false,"errorMessage":"No model"}]"#,
        ], [
            "PreCompact", "Stop", "PreCompact", "Interrupt", "PreCompact", "StopFailure", "PreCompact", "PostCompact",
            "UserPromptSubmit", "PreCompact", "PostCompact",
        ].map { name in
            #"{"hook_event_name":"\#(name)","session_id":"A","cwd":"/work/projA"\#(name == "StopFailure" ? #","error_details":"No model""# : "")}"#
        })
    }

    /// A subagent runs in a Pi of its own or as another session of this one; `/new`, `/reload` and a Pi with its own
    /// terminal UI start no subagent.
    func testSubagentsReportUnderTheirSession() throws {
        let child = [
            #"["load"]"#,
            #"["session_start",{"reason":"startup"},{"id":"B","mode":"json"}]"#,
            #"["before_agent_start",{"prompt":"look"},{"id":"B"}]"#,
            #"["agent_start",{},{"id":"B"}]"#,
            #"["session_info_changed",{"name":"Kid"},{"id":"B"}]"#,
            #"["agent_settled",{"aborted":false},{"id":"B"}]"#,
            #"["session_shutdown",{"reason":"quit"},{"id":"B"}]"#,
        ]
        let childRecords = [
            #"{"hook_event_name":"SubagentStart","session_id":"A","cwd":"/work/projA","agent_id":"B","prompt":"look"}"#,
            #"{"hook_event_name":"SubagentStop","session_id":"A","cwd":"/work/projA","agent_id":"B","last_assistant_message":""}"#,
        ]
        try check(child, childRecords, environment: ["SIDEPULSE_PI_SESSION": "A"])
        try check([
            #"["session_start",{"reason":"startup"},{"mode":"rpc"}]"#,
            #"["session_shutdown",{"reason":"reload"}]"#,
            #"["load"]"#,
            #"["session_start",{"reason":"reload"},{"mode":"rpc"}]"#,
        ] + child + [
            #"["load"]"#,
            #"["session_start",{"reason":"startup"},{"id":"C","mode":"tui"}]"#,
            #"["session_shutdown",{"reason":"new"},{"id":"C"}]"#,
            #"["load"]"#,
            #"["session_start",{"reason":"new"},{"id":"D","mode":"rpc"}]"#,
        ], [#"{"hook_event_name":"SessionStart","session_id":"A","cwd":"/work/projA"}"#] + childRecords + [
            #"{"hook_event_name":"SessionStart","session_id":"C","cwd":"/work/projA"}"#,
            #"{"hook_event_name":"SessionStart","session_id":"D","cwd":"/work/projA"}"#,
        ])
    }

    /// Regression: Pi's SDK starts a session without `session_start` unless its extensions are bound, so such a subagent
    /// showed as a session of its own; and a disposed session kept adopting the ones after it.
    func testSessionsStartedThroughTheSDK() throws {
        let run = { (id: String) in [#"["agent_start",{},{"id":"\#(id)","mode":"print"}]"#,
                                     #"["agent_settled",{"aborted":false},{"id":"\#(id)","mode":"print"}]"#] }
        try check([#"["session_start",{"reason":"startup"},{"mode":"print"}]"#, #"["load"]"#] + run("B")
            + [#"["dispose","A"]"#, #"["load"]"#, #"["session_start",{"reason":"startup"},{"id":"C","mode":"print"}]"#] + run("C"), [
            #"{"hook_event_name":"SessionStart","session_id":"A","cwd":"/work/projA"}"#,
            #"{"hook_event_name":"SubagentStart","session_id":"A","cwd":"/work/projA","agent_id":"B"}"#,
            #"{"hook_event_name":"SubagentStop","session_id":"A","cwd":"/work/projA","agent_id":"B","last_assistant_message":""}"#,
            #"{"hook_event_name":"SessionStart","session_id":"C","cwd":"/work/projA"}"#,
            #"{"hook_event_name":"UserPromptSubmit","session_id":"C","cwd":"/work/projA"}"#,
            #"{"hook_event_name":"Stop","session_id":"C","cwd":"/work/projA","last_assistant_message":""}"#,
        ])
    }

    func testQueuedRecordsAreSentWhenPiExits() throws {
        let box = try HookInstallSandbox()
        let names = try records(box, [
            #"["session_start",{"reason":"startup"}]"#, #"["agent_start"]"#, #"["session_shutdown",{"reason":"quit"}]"#,
        ], exitAtOnce: true, extraCLI: "sleep 0.3\n").map { try XCTUnwrap(JSONValue.parse($0)["hook_event_name"]?.stringValue) }
        XCTAssertEqual(names.suffix(3), ["SessionStart", "UserPromptSubmit", "Interrupt"])
        XCTAssertLessThanOrEqual(names.count, 4, "only the record that was being sent may repeat")
    }

    // MARK: Helpers

    private func check(_ steps: [String], _ expected: [String], environment: [String: String] = [:],
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let received = try records(try HookInstallSandbox(), steps, environment: environment)
        XCTAssertEqual(received.count, expected.count, received.joined(separator: "\n"), file: file, line: line)
        for (record, expected) in zip(received, expected) { XCTAssertEqual(record, expected, file: file, line: line) }
    }

    /// Each step is `[event name, event, context]`; `["load"]` loads the extension again, as Pi does for each session,
    /// `["dispose", id]` makes that session's contexts throw, and `["SIGINT"]` signals the process.
    private func records(_ box: HookInstallSandbox, _ steps: [String], exitAtOnce: Bool = false, extraCLI: String = "",
                         environment: [String: String] = [:], status: Int32 = 0) throws -> [String] {
        let lines = try box.runPlugin(PiExtensionInstaller.self, driver: Self.driver,
                                      config: #"{"exitAtOnce":\#(exitAtOnce),"steps":[\#(steps.joined(separator: ",\n"))]}"#,
                                      extraCLI: extraCLI, environment: ["SIDEPULSE_PI_SESSION": ""].merging(environment) { $1 }, status: status)
        let origin = #","agent_origin":"Pi"}"#
        XCTAssertTrue(lines.allSatisfy { $0.hasSuffix(origin) }, lines.joined(separator: "\n"))
        return lines.map { String($0.dropLast(origin.count)) + "}" }
    }

    private static let driver = """
    import { readFileSync } from "node:fs"
    const { exitAtOnce, steps } = JSON.parse(readFileSync("driver.json", "utf8"))
    const { default: extension } = await import("./sidepulse.js")
    let handlers
    const gone = new Set()
    // Like the signal-exit library in Pi, which ends the process only when no other listener is there.
    const signalExit = () => {
      if (process.listenerCount("SIGINT") > 1) return
      process.off("SIGINT", signalExit)
      process.kill(process.pid, "SIGINT")
    }
    if (steps.some(([name]) => name === "SIGINT")) process.on("SIGINT", signalExit)
    const load = () => { handlers = {}; extension({ on: (name, handler) => { handlers[name] = handler } }) }
    load()
    for (const [name, event = {}, { id = "A", mode = "tui", name: title, idle = true } = {}] of steps) {
      if (name === "load") { load(); continue }
      if (name === "dispose") { gone.add(event); continue }
      if (name === "SIGINT") { process.kill(process.pid, "SIGINT"); await new Promise((resolve) => setTimeout(resolve, 5000)); continue }
      if (name === "agent_end") continue
      const sessionManager = { getSessionId: () => id, getSessionName: () => title }
      const ctx = { mode, sessionManager, isIdle: () => idle, get cwd() { if (gone.has(id)) throw new Error("stale"); return "/work/projA" } }
      if (await handlers[name](event, ctx) !== undefined) console.log(`${name} returned a value`)
    }
    if (exitAtOnce) process.exit(0)
    const deadline = Date.now() + 20000
    const poll = setInterval(() => {
      const state = globalThis.__sidepulsePi1
      if (state.queue.length === 0 && !state.running || Date.now() > deadline) clearInterval(poll)
    }, 20)
    """
}
