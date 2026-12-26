import Synchronization
import XCTest
import SidePulseCore
@testable import SidePulseStreamDeck

final class CapturedOutput: StreamDeckOutput {
    var messages: [JSONObject] = []

    func send(_ message: JSONObject) { messages.append(message) }

    var events: [String] { messages.compactMap { $0["event"]?.stringValue } }

    /// The images sent to `context`, in order.
    func images(for context: String) -> [String] {
        messages.filter { $0["event"] == .string("setImage") && $0["context"] == .string(context) }
            .compactMap { $0["payload"]?["image"]?.stringValue }
    }
}

final class StatusPluginTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private var output = CapturedOutput()
    private var current: MonitorSnapshot?
    private var loads = 0
    private var outcome = SidePulseOpener.Outcome.opened
    private var opens = 0

    private func snapshot(_ modes: [(String, AgentMode)]) -> MonitorSnapshot {
        let statuses = modes.enumerated().map { index, item in
            AgentStatus(provider: item.0, agentID: "\(item.0):session:\(index)", displayName: "s\(index)", mode: item.1,
                        updatedAt: now.addingTimeInterval(-5), eventName: "PreToolUse")
        }
        return SnapshotBuilder.build(statuses: statuses, config: MonitorConfig(), now: now, sources: [])
    }

    private func makePlugin() -> StatusPlugin {
        let source = StatusSource(load: { [unowned self] in loads += 1; return current },
                                  monitorConfig: { MonitorConfig() })
        let opener = SidePulseOpener(requestSettings: { [unowned self] in opens += 1; return outcome == .opened },
                                     isRunning: { [unowned self] in outcome == .headless },
                                     launchApp: { false })
        return StatusPlugin(output: output, source: source, opener: opener, background: nil, usesTimers: false)
    }

    private func event(_ name: String, context: String = "key1", settings: JSONObject = JSONObject(),
                       action: String = StatusPlugin.actionUUID) -> StreamDeckEvent {
        StreamDeckEvent(event: name, action: action, context: context, payload: ["settings": .object(settings)])
    }

    private func expectedImage(_ tile: StreamDeckTile, frame: Int = 0) throws -> String {
        TileRenderer.dataURL(png: try XCTUnwrap(TileRenderer.keyPNG(tile, frame: frame)))
    }

    func testWillAppearLoadsStatusAndDrawsTheKey() throws {
        current = snapshot([("claude", .waitingForInput)])
        let plugin = makePlugin()
        plugin.handle(event("willAppear"))
        XCTAssertEqual(loads, 1)
        XCTAssertEqual(output.images(for: "key1"),
                       [try expectedImage(StreamDeckTile(glyph: .ask, label: "Ask", detail: "1 active"))])
    }

    func testNoRuntimeDrawsOff() throws {
        let plugin = makePlugin()
        plugin.handle(event("willAppear"))
        XCTAssertEqual(output.images(for: "key1"),
                       [try expectedImage(StreamDeckTile(glyph: .off, label: "Off", detail: "Press to start"))])
    }

    func testUnchangedStatusSendsNoNewImage() {
        current = snapshot([("codex", .completed)])
        let plugin = makePlugin()
        plugin.handle(event("willAppear"))
        plugin.refresh()
        plugin.refresh()
        XCTAssertEqual(loads, 3)
        XCTAssertEqual(output.images(for: "key1").count, 1)

        current = snapshot([("codex", .working)])
        plugin.refresh()
        XCTAssertEqual(output.images(for: "key1").count, 2)
    }

    func testReappearingKeyIsDrawnAgain() {
        current = snapshot([("codex", .completed)])
        let plugin = makePlugin()
        plugin.handle(event("willAppear"))
        plugin.handle(event("willDisappear"))
        XCTAssertTrue(plugin.keys.isEmpty)
        plugin.refresh()
        XCTAssertEqual(loads, 1, "no visible key, so no polling")
        plugin.handle(event("willAppear"))
        XCTAssertEqual(output.images(for: "key1").count, 2)
    }

    func testKeyShownAgainWaitsForFreshStatus() throws {
        current = snapshot([("codex", .waitingForInput)])
        let plugin = makePlugin()
        plugin.handle(event("willAppear"))
        plugin.handle(event("willDisappear"))
        current = snapshot([("codex", .completed)])
        plugin.handle(event("willAppear"))
        XCTAssertEqual(output.images(for: "key1"), [
            try expectedImage(StreamDeckTile(glyph: .ask, label: "Ask", detail: "1 active")),
            try expectedImage(StreamDeckTile(glyph: .done, label: "Done")),
        ])
    }

    func testSettingsChoosesTheProvider() throws {
        current = snapshot([("claude", .working), ("codex", .completed)])
        let plugin = makePlugin()
        plugin.handle(event("willAppear"))
        plugin.handle(event("didReceiveSettings", settings: ["provider": .string("codex")]))
        XCTAssertEqual(output.images(for: "key1").last,
                       try expectedImage(StreamDeckTile(glyph: .done, heading: "Codex", label: "Done")))
        XCTAssertEqual(plugin.keys["key1"], KeySettings(provider: .codex))
    }

    func testSettingsForAnUnknownKeyAreIgnored() {
        let plugin = makePlugin()
        plugin.handle(event("didReceiveSettings", context: "other", settings: ["provider": .string("codex")]))
        XCTAssertTrue(plugin.keys.isEmpty)
        XCTAssertTrue(output.messages.isEmpty)
    }

    func testOtherActionsAreIgnored() {
        let plugin = makePlugin()
        plugin.handle(event("willAppear", action: "com.example.other"))
        XCTAssertTrue(plugin.keys.isEmpty)
        XCTAssertEqual(loads, 0)
    }

    func testAnimationRedrawsOnlyAnimatingKeys() throws {
        current = snapshot([("claude", .working), ("codex", .completed)])
        let plugin = makePlugin()
        plugin.handle(event("willAppear", context: "all"))
        plugin.handle(event("willAppear", context: "codex", settings: ["provider": .string("codex")]))
        plugin.handle(event("willAppear", context: "still", settings: ["animate": .bool(false)]))
        plugin.advanceAnimation()
        plugin.advanceAnimation()

        let working = StreamDeckTile(glyph: .working, label: "Working", detail: "1 active")
        XCTAssertEqual(output.images(for: "all"),
                       [try expectedImage(working), try expectedImage(working, frame: 1), try expectedImage(working, frame: 2)])
        XCTAssertEqual(output.images(for: "codex").count, 1)
        XCTAssertEqual(output.images(for: "still"), [try expectedImage(working)])
    }

    func testKeyPressOpensSidePulse() {
        let plugin = makePlugin()
        plugin.handle(event("willAppear"))
        output.messages.removeAll()
        plugin.handle(event("keyDown"))
        XCTAssertEqual(opens, 1)
        XCTAssertFalse(output.events.contains("showAlert"))
    }

    func testPressWhileOpeningIsIgnored() {
        let gate = DispatchSemaphore(value: 0)
        let presses = Mutex(0)
        let opener = SidePulseOpener(requestSettings: { presses.withLock { $0 += 1 }; gate.wait(); return true },
                                     isRunning: { false }, launchApp: { false })
        let queue = DispatchQueue(label: "plugin")
        let plugin = StatusPlugin(output: output, source: StatusSource(load: { nil }, monitorConfig: { MonitorConfig() }),
                                  opener: opener, queue: queue, background: DispatchQueue(label: "status"),
                                  usesTimers: false)
        queue.sync {
            plugin.handle(event("keyDown"))
            plugin.handle(event("keyDown"))
        }
        gate.signal()
        let deadline = Date().addingTimeInterval(5)
        while queue.sync(execute: { plugin.opening }), Date() < deadline { usleep(10_000) }
        XCTAssertEqual(presses.withLock { $0 }, 1)

        queue.sync { plugin.handle(event("keyDown")) }
        gate.signal()
        while queue.sync(execute: { plugin.opening }), Date() < deadline { usleep(10_000) }
        XCTAssertEqual(presses.withLock { $0 }, 2)
    }

    func testFailedPressShowsAnAlertAndLogs() {
        outcome = .headless
        let plugin = makePlugin()
        plugin.handle(event("keyDown"))
        XCTAssertEqual(output.events, ["logMessage", "showAlert"])
        XCTAssertEqual(output.messages.last?["context"], .string("key1"))
    }

    /// A reply can arrive after its key is gone; neither it nor its config may be shown on the next appearance.
    func testAReplyFromBeforeTheKeyDisappearedIsDiscarded() throws {
        for reappearsFirst in [false, true] {
            output = CapturedOutput()
            let replies = Mutex([snapshot([("claude", .waitingForInput)]), snapshot([("claude", .completed)])])
            let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
            let queue = DispatchQueue(label: "plugin"), background = DispatchQueue(label: "status")
            let source = StatusSource(load: {
                entered.signal()
                release.wait()
                return replies.withLock { $0.removeFirst() }
            }, monitorConfig: { MonitorConfig() })
            let opener = SidePulseOpener(requestSettings: { true }, isRunning: { true }, launchApp: { true })
            let plugin = StatusPlugin(output: output, source: source, opener: opener, queue: queue,
                                      background: background, usesTimers: false)
            func finishRequest() {
                release.signal()
                background.sync {}
                queue.sync {}
            }

            queue.sync { plugin.handle(event("willAppear")) }
            XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
            queue.sync { plugin.handle(event("willDisappear")) }
            if reappearsFirst { queue.sync { plugin.handle(event("willAppear")) } }
            finishRequest()
            if !reappearsFirst { queue.sync { plugin.handle(event("willAppear")) } }
            XCTAssertEqual(entered.wait(timeout: .now() + 5), .success, "asks again (reappears first: \(reappearsFirst))")
            XCTAssertEqual(queue.sync { output.images(for: "key1") }, [], "reappears first: \(reappearsFirst)")
            finishRequest()
            XCTAssertEqual(queue.sync { output.images(for: "key1") },
                           [try expectedImage(StreamDeckTile(glyph: .done, label: "Done"))])
        }
    }

    func testSwitchingAKeyToOneAgentUsesTheConfiguredIdleTimeout() throws {
        let config = MonitorConfig(staleAfter: 4 * 3600)
        let waiting = AgentStatus(provider: "claude", agentID: "claude:session:1", displayName: "s1", mode: .waitingForInput,
                                  updatedAt: now.addingTimeInterval(-2 * 3600), eventName: "PermissionRequest")
        let snapshot = SnapshotBuilder.build(statuses: [waiting], config: config, now: now, sources: [])
        let plugin = StatusPlugin(output: output, source: StatusSource(load: { snapshot }, monitorConfig: { config }),
                                  opener: SidePulseOpener(requestSettings: { true }, isRunning: { true }, launchApp: { true }),
                                  background: nil, usesTimers: false)
        plugin.handle(event("willAppear"))
        plugin.handle(event("didReceiveSettings", settings: ["provider": .string("claude")]))
        XCTAssertEqual(output.images(for: "key1").last,
                       try expectedImage(StreamDeckTile(glyph: .ask, heading: "Claude Code", label: "Ask", detail: "1 active")))
    }

    /// `reload-settings` can hold the runtime's queue for 2 s while an LED write is stuck.
    func testABusyRuntimeIsNotShownAsOff() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("sp-busy-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = SidePulsePaths(environment: ["SIDEPULSE_HOME": home.path], home: home)
        try paths.ensureDirectories()
        let server = EventSocketServer(path: paths.socketPath) { _ in
            Thread.sleep(forTimeInterval: 2)
            return Data(MonitorSnapshot.empty().toJSON().serialized().utf8)
        }
        try server.start()
        defer { server.stop() }
        XCTAssertNotNil(StatusSource.live(paths: paths).load())
    }
}
