import XCTest
@testable import SidePulseCore

/// Payload shapes come from a recorded Antigravity CLI 1.6.4 run.
final class HookAntigravityTests: XCTestCase {
    private let cli = "/Users/tester/.local/bin/sidepulse"
    private let common = #""conversationId":"f13a94d7","rootConversationId":"f13a94d7","cwd":"/work/app","workspacePaths":["/work"],"#
        + #""lastUserInput":"Fix the test","transcriptPath":"/Users/t/.gemini/antigravity-cli/brain/f13a94d7/.system_generated/logs/transcript_full.jsonl""#

    private func record(_ event: String?, _ extra: String = "", common: String? = nil) -> JSONObject {
        let payload = "{" + (common ?? self.common) + (extra.isEmpty ? "" : "," + extra) + "}"
        return HookRuntime.makeRecord(provider: .antigravity, event: event, payload: Data(payload.utf8),
                                      now: Date(timeIntervalSince1970: 1_790_000_000), origin: "Antigravity")
    }

    private func mode(_ record: JSONObject) -> AgentMode? {
        EventParser.parseRecord(provider: "antigravity", object: record).flatMap(ModeClassifier.mode)
    }

    // MARK: Payloads

    func testRecordedTurn() {
        let start = record("SessionStart")
        XCTAssertEqual(start["session_id"], .string("f13a94d7"))
        XCTAssertEqual(start["cwd"], .string("/work/app"))
        XCTAssertEqual(start["agent_origin"], .string("Antigravity CLI"))
        XCTAssertNil(start["agent_id"])
        XCTAssertNil(start["prompt"])
        XCTAssertEqual(mode(start), .idleReady)

        let prompt = record("PreInvocation", #""invocationNum":0"#)
        XCTAssertEqual(prompt["prompt"], .string("Fix the test"))
        XCTAssertEqual(mode(prompt), .working)
        XCTAssertNil(record("PreInvocation", #""invocationNum":1"#)["prompt"], "a follow-up call repeats the old prompt")

        let call = #""toolCall":{"id":"call_1","name":"run_command","args":{"CommandLine":"npm test"}}"#
        XCTAssertEqual(record("PreToolUse", call)["tool_name"], .string("run_command"))
        XCTAssertEqual(mode(record("PreToolUse", call)), .toolRunning)
        XCTAssertEqual(mode(record("PostToolUse", call + #","error":"""#)), .working)
        let failed = record("PostToolUse", call + #","error":"exit status 1""#)
        XCTAssertEqual(failed["error_details"], .string("exit status 1"))
        XCTAssertEqual(mode(failed), .blockedError)
        for tool in ["ask_question", "ask_permission"] {
            XCTAssertEqual(mode(record("PreToolUse", #""toolCall":{"name":"\#(tool)"}"#)), .waitingForInput, tool)
            XCTAssertEqual(mode(record("PostToolUse", #""toolCall":{"name":"\#(tool)"}"#)), .working, tool)
        }
    }

    func testStopReasons() {
        for (fields, expected) in [
            (#""terminationReason":"NO_TOOL_CALL","error":"","fullyIdle":true"#, AgentMode.completed),
            (#""terminationReason":"NO_TOOL_CALL","fullyIdle":false"#, .working),
            (#""terminationReason":"USER_CANCELED","fullyIdle":true"#, .idleReady),
            (#""terminationReason":"ERROR""#, .blockedError), (#""terminationReason":"error""#, .blockedError),
            (#""terminationReason":"MAX_INVOCATIONS""#, .blockedError), (#""error":"Connection lost""#, .blockedError),
        ] {
            XCTAssertEqual(mode(record("Stop", fields)), expected, fields)
        }
    }

    func testSubagentsReportUnderTheirRootConversation() {
        let sub = #""conversationId":"child","rootConversationId":"root","cwd":"/w""#
        for (event, name) in [("SessionStart", "SubagentStart"), ("PreInvocation", "PreInvocation"), ("Stop", "SubagentStop")] {
            let record = record(event, common: sub)
            XCTAssertEqual(record["hook_event_name"], .string(name))
            XCTAssertEqual(record["session_id"], .string("root"))
            XCTAssertEqual(record["agent_id"], .string("child"))
        }

        let engine = StatusEngine()
        for (event, extra, common) in [("PreInvocation", "", #""conversationId":"root""#), ("PreInvocation", "", sub),
                                       ("Stop", #""fullyIdle":false"#, #""conversationId":"root""#)] {
            engine.ingest(provider: "antigravity", line: record(event, extra, common: common))
        }
        XCTAssertEqual(engine.statuses["antigravity:agent:child"]?.mode, .working)
        XCTAssertEqual(engine.statuses["antigravity:session:root"]?.mode, .working)
        engine.ingest(provider: "antigravity", line: record("Stop", #""fullyIdle":true"#, common: #""conversationId":"root""#))
        XCTAssertEqual(engine.statuses.mapValues(\.mode), ["antigravity:agent:child": .completed, "antigravity:session:root": .completed])
    }

    func testOlderPayloadsAndOrigins() {
        let old = #""conversationId":"c","workspacePaths":["/work"],"transcriptPath":"\#("/a/antigravity-ide/brain/c/log")""#
        XCTAssertEqual(record("Stop", common: old)["cwd"], .string("/work"))
        XCTAssertEqual(record("Stop", common: old)["agent_origin"], .string("Antigravity IDE"))
        XCTAssertEqual(record("Stop", common: old.replacingOccurrences(of: "-ide", with: ""))["agent_origin"], .string("Antigravity App"))
        XCTAssertEqual(record("Stop", common: #""conversationId":"c""#)["agent_origin"], .string("Antigravity"))
        XCTAssertEqual(record(nil, #""hookEventName":"Stop""#)["hook_event_name"], .string("Stop"))
    }

    func testPayloadsWithoutAConversationOrKnownEventAreNotLogged() throws {
        XCTAssertNil(record("Stop", common: #""x":1"#)["hook_event_name"])
        XCTAssertNil(record("PostInvocation")["hook_event_name"])
        let root = IPCTestSupport.makeShortTempDir()
        defer { IPCTestSupport.remove(root) }
        let paths = SidePulsePaths(environment: ["SIDEPULSE_HOME": root.path], home: root)
        let arguments = ["--provider", "antigravity", "--event", "PreToolUse"]
        for payload in ["{}", "invalid json", ""] {
            XCTAssertEqual(HookRuntime.run(arguments: arguments, stdin: Data(payload.utf8), environment: [:], paths: paths), 0)
        }
        let log = (try? String(contentsOf: paths.logFile(for: "antigravity"), encoding: .utf8)) ?? ""
        XCTAssertFalse(log.contains("PreToolUse"), log)
    }

    /// "allow" keeps the normal permission checks, checked against Antigravity CLI 1.6.4; "auto_approve" skips them.
    func testOnlyAntigravityGetsAReply() {
        XCTAssertEqual(HookRuntime.reply(arguments: ["--provider", "antigravity", "--event", "PreToolUse"]), #"{"decision":"allow"}"#)
        XCTAssertEqual(HookRuntime.reply(arguments: ["--provider", "antigravity", "--event=Stop"]), "{}")
        for provider in HookProvider.allCases where provider != .antigravity {
            XCTAssertNil(HookRuntime.reply(arguments: ["--provider", provider.rawValue, "--event", "PreToolUse"]))
        }
    }

    // MARK: Installing

    func testInstallKeepsOtherHooksAndUninstallRestoresThem() throws {
        let box = try HookInstallSandbox()
        let file = box.paths.antigravityHooksFile
        XCTAssertEqual(file, box.home.appendingPathComponent(".gemini/config/hooks.json"))
        let mine = #"{"type":"command","command":"./format"}"#
        let original = try JSONValue.parse(#"{"formatter":{"Stop":[\#(mine)]},"sidepulse":{"Stop":[\#(mine)],"enabled":false,"#
            + #""PreToolUse":[{"matcher":"view_file","hooks":[\#(mine)]}]}}"#).serialized(pretty: true) + "\n"
        try box.write(original, to: file)

        XCTAssertTrue(try HookInstaller.perform(.install, provider: .antigravity, paths: box.paths, cliPath: cli, dryRun: true).changed)
        XCTAssertEqual(try box.read(file), original, "a dry run writes nothing")
        let installed = try HookInstaller.perform(.install, provider: .antigravity, paths: box.paths, cliPath: cli)
        XCTAssertTrue(installed.changed)
        XCTAssertEqual(try box.read(try XCTUnwrap(installed.backupPath)), original)
        XCTAssertEqual(installed.notes.count, 1, "the group is turned off")
        let text = try box.read(file)
        let root = try JSONValue.parse(text)
        XCTAssertEqual(root["formatter"]?["Stop"]?.arrayValue?.count, 1)
        XCTAssertEqual(root["sidepulse"]?["enabled"], .bool(false))
        XCTAssertEqual(root["sidepulse"]?["Stop"]?.arrayValue?.map { $0["command"]?.stringValue },
                       ["./format", "\(cli) hook-log --provider antigravity --event Stop ; true"])
        XCTAssertEqual(root["sidepulse"]?["PreToolUse"]?.arrayValue?.last?["hooks"]?.arrayValue?.first?["command"]?.stringValue,
                       "\(cli) hook-log --provider antigravity --event PreToolUse ; true")
        XCTAssertEqual(AntigravityHookInstaller.installedEvents(in: text), HookProvider.antigravity.events)

        XCTAssertFalse(try AntigravityHookInstaller.install(paths: box.paths, cliPath: cli, dryRun: false).changed)
        XCTAssertEqual(try box.read(file), text)
        XCTAssertTrue(try AntigravityHookInstaller.install(paths: box.paths, cliPath: "/other/sidepulse", dryRun: false).changed)
        XCTAssertEqual(AntigravityHookInstaller.hookCLIPaths(in: try box.read(file)), ["/other/sidepulse"])

        XCTAssertTrue(try HookInstaller.perform(.uninstall, provider: .antigravity, paths: box.paths, cliPath: nil).changed)
        XCTAssertEqual(try JSONValue.parse(try box.read(file)), try JSONValue.parse(original))
        XCTAssertFalse(try AntigravityHookInstaller.uninstall(paths: box.paths, dryRun: false).changed)
    }

    func testFreshInstallAndUninstall() throws {
        let box = try HookInstallSandbox()
        let file = box.paths.antigravityHooksFile
        XCTAssertFalse(HookProvider.antigravity.isDetected(box.paths))
        XCTAssertFalse(try AntigravityHookInstaller.uninstall(paths: box.paths, dryRun: false).changed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let result = try AntigravityHookInstaller.install(paths: box.paths, cliPath: cli, dryRun: false)
        XCTAssertNil(result.backupPath)
        XCTAssertEqual(result.notes, [])
        XCTAssertTrue(HookProvider.antigravity.isDetected(box.paths))
        _ = try AntigravityHookInstaller.uninstall(paths: box.paths, dryRun: false)
        XCTAssertEqual(try JSONValue.parse(try box.read(file)), .object([:]), "our empty group goes too")
    }

    func testUnexpectedShapesAreRefusedUntouched() throws {
        let box = try HookInstallSandbox()
        let file = box.paths.antigravityHooksFile
        for text in ["[]", #"{"sidepulse":[]}"#, #"{"sidepulse":{"Stop":{}}}"#, "{"] {
            try box.write(text, to: file)
            XCTAssertThrowsError(try AntigravityHookInstaller.install(paths: box.paths, cliPath: cli, dryRun: false), text) {
                XCTAssertTrue(String(describing: $0).contains(file.path), String(describing: $0))
            }
            XCTAssertEqual(try box.read(file), text)
        }
    }

    func testDoctor() throws {
        let box = try HookInstallSandbox()
        let bundled = try box.makeBundledCLI()
        _ = try AntigravityHookInstaller.install(paths: box.paths, cliPath: bundled, dryRun: false)
        var info = HookDoctor.inspect(paths: box.paths, provider: .antigravity)
        XCTAssertTrue(info.fullyInstalled, HookDoctor.renderText([info]))
        XCTAssertTrue(HookDoctor.renderText([info]).contains("  hooks: installed (5/5 events)\n"))

        let off = try box.read(box.paths.antigravityHooksFile).replacingOccurrences(of: "\"SessionStart\"", with: "\"enabled\": false, \"SessionStart\"")
        try box.write(off, to: box.paths.antigravityHooksFile)
        info = HookDoctor.inspect(paths: box.paths, provider: .antigravity)
        XCTAssertFalse(info.fullyInstalled)
        XCTAssertEqual(info.statusText, "Installed, but Antigravity hooks are disabled")
        XCTAssertTrue(HookDoctor.renderText([info]).contains("  hooks feature: disabled (\"enabled\": false on the sidepulse group"))

        try box.write("[1]", to: box.paths.antigravityHooksFile)
        XCTAssertEqual(HookDoctor.inspect(paths: box.paths, provider: .antigravity).error, "the top level is not a JSON object")
    }

    func testCommandsRoundTripTheCLIPath() {
        for path in [cli, "/Users/o'brien/My Apps/sidepulse"] {
            for event in HookProvider.antigravity.events {
                let command = HookCommand.command(cliPath: path, provider: .antigravity, event: event)
                XCTAssertEqual(HookCommand.cliPath(of: command), path)
                XCTAssertTrue(HookCommand.isSidePulseCommand(command))
            }
        }
        XCTAssertNil(HookCommand.cliPath(of: "\(cli) hook-log --provider antigravity ; true"), "every command names its event")
    }
}
