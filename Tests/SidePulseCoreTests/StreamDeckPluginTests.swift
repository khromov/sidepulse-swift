import XCTest
@testable import SidePulseCore

final class StreamDeckPluginTests: XCTestCase {
    private var tmp: URL!
    private var app: URL!
    private var paths: SidePulsePaths!
    private var folder: URL { paths.streamDeckPluginDir }

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sp-streamdeck-\(UUID().uuidString)")
        let home = tmp.appendingPathComponent("home", isDirectory: true)
        paths = SidePulsePaths(environment: ["HOME": home.path], home: home)
        app = try makeApp("Applications")
        try FileManager.default.createDirectory(at: paths.streamDeckDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    /// Returns the app binary, which is what the running app passes.
    private func makeApp(_ parent: String, manifest: String = #"{"Version":"1.0.0.0"}"#) throws -> URL {
        let contents = tmp.appendingPathComponent("\(parent)/SidePulse.app/Contents", isDirectory: true)
        for path in ["MacOS/SidePulse", "Helpers/sidepulse-streamdeck", "Resources/StreamDeck/manifest.json",
                     "Resources/StreamDeck/ui/status.html", "Resources/StreamDeck/imgs/plugin/icon.png"] {
            let url = contents.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((path.hasSuffix(".json") ? manifest : path).utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        return contents.appendingPathComponent("MacOS/SidePulse")
    }

    private func state(_ app: URL? = nil) -> StreamDeckPluginState {
        StreamDeckPlugin.state(paths: paths, runningExecutable: (app ?? self.app).path)
    }

    private func updateAtLaunch(_ app: URL) throws -> Bool {
        try StreamDeckPlugin.updateAtLaunch(paths: paths, runningExecutable: app.path)
    }

    private func pluginsFolder() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path)
    }

    func testInstallWritesAManifestAndLinksIntoTheApp() throws {
        XCTAssertEqual(state(), .notInstalled)
        try StreamDeckPlugin.install(paths: paths, runningExecutable: app.path)
        XCTAssertEqual(state(), .installed)
        XCTAssertEqual(try pluginsFolder(), ["io.sidepulse.swift.streamdeck.sdPlugin"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["bin", "imgs", "manifest.json", "ui"])
        let contents = tmp.appendingPathComponent("Applications/SidePulse.app/Contents").path
        for (link, target) in ["bin/sidepulse-streamdeck": "Helpers/sidepulse-streamdeck",
                               "imgs": "Resources/StreamDeck/imgs", "ui": "Resources/StreamDeck/ui"] {
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: folder.appendingPathComponent(link).path),
                           "\(contents)/\(target)")
        }
        let manifest = folder.appendingPathComponent("manifest.json").path
        XCTAssertThrowsError(try FileManager.default.destinationOfSymbolicLink(atPath: manifest))
        XCTAssertEqual(FileUtil.readText(URL(fileURLWithPath: manifest)), #"{"Version":"1.0.0.0"}"#)
    }

    func testLaunchUpdatesOnlyAnOutdatedPlugin() throws {
        XCTAssertFalse(try updateAtLaunch(app))
        XCTAssertEqual(state(), .notInstalled)
        try StreamDeckPlugin.install(paths: paths, runningExecutable: app.path)
        XCTAssertFalse(try updateAtLaunch(app))

        _ = try makeApp("Applications", manifest: #"{"Version":"1.1.0.0"}"#)
        XCTAssertEqual(state(), .outdated)
        XCTAssertTrue(try updateAtLaunch(app))
        XCTAssertEqual(state(), .installed)
        XCTAssertEqual(FileUtil.readText(folder.appendingPathComponent("manifest.json")), #"{"Version":"1.1.0.0"}"#)
        XCTAssertEqual(try pluginsFolder().count, 1)
    }

    func testLaunchFollowsAMovedApp() throws {
        try StreamDeckPlugin.install(paths: paths, runningExecutable: app.path)
        let moved = try makeApp("Elsewhere")
        try FileManager.default.removeItem(at: tmp.appendingPathComponent("Applications"))
        XCTAssertEqual(state(moved), .outdated)
        XCTAssertTrue(try updateAtLaunch(moved))
        XCTAssertEqual(state(moved), .installed)
    }

    func testALinkedFolderIsReplacedOnlyByInstallAndItsTargetSurvives() throws {
        let checkout = tmp.appendingPathComponent("checkout", isDirectory: true)
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let kept = checkout.appendingPathComponent("bin/sidepulse-streamdeck")
        try Data("dev".utf8).write(to: kept)
        try FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: folder.path, withDestinationPath: checkout.path)

        XCTAssertEqual(state(), .foreign(target: checkout.path))
        XCTAssertFalse(try updateAtLaunch(app))
        try StreamDeckPlugin.install(paths: paths, runningExecutable: app.path)
        XCTAssertEqual(state(), .installed)
        XCTAssertEqual(FileUtil.readText(kept), "dev")
        XCTAssertEqual(try pluginsFolder().count, 1)
    }

    func testAPackagedCopyIsForeign() throws {
        let binary = folder.appendingPathComponent("bin/sidepulse-streamdeck")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: binary)
        XCTAssertEqual(state(), .foreign(target: nil))
        XCTAssertFalse(try updateAtLaunch(app))
    }

    func testAFolderWhoseBinaryLinksOutsideAnAppIsForeign() throws {
        let other = tmp.appendingPathComponent("checkout/bin/sidepulse-streamdeck")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("bin/sidepulse-streamdeck"),
                                                   withDestinationURL: other)
        XCTAssertEqual(state(), .foreign(target: nil))
        XCTAssertFalse(try updateAtLaunch(app))
    }

    func testUninstallLeavesTheAppAlone() throws {
        try StreamDeckPlugin.uninstall(paths: paths)
        try StreamDeckPlugin.install(paths: paths, runningExecutable: app.path)
        try StreamDeckPlugin.uninstall(paths: paths)
        XCTAssertEqual(state(), .notInstalled)
        let contents = tmp.appendingPathComponent("Applications/SidePulse.app/Contents")
        for path in ["Helpers/sidepulse-streamdeck", "Resources/StreamDeck/ui/status.html", "Resources/StreamDeck/imgs/plugin/icon.png"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: contents.appendingPathComponent(path).path), path)
        }
    }

    func testStatesWithoutStreamDeckOrAStableApp() throws {
        try FileManager.default.removeItem(at: paths.streamDeckDir)
        XCTAssertEqual(state(), .streamDeckMissing)
        XCTAssertEqual(state(tmp.appendingPathComponent(".build/debug/SidePulseApp")),
                       .unavailable(reason: StreamDeckPlugin.notInAppMessage))
        let translocated = try makeApp("AppTranslocation/0A1B/d")
        XCTAssertEqual(state(translocated), .unavailable(reason: HookCLIPath.translocatedMessage))
        XCTAssertThrowsError(try StreamDeckPlugin.install(paths: paths, runningExecutable: translocated.path)) {
            XCTAssertEqual(($0 as? LocalizedError)?.errorDescription, HookCLIPath.translocatedMessage)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.streamDeckDir.path))
    }

    func testSettingsRowOffersTheRightButtons() {
        let home = URL(fileURLWithPath: "/Users/me")
        func buttons(_ state: StreamDeckPluginState) -> [String] {
            let summary = StreamDeckPluginPresentation.summary(state, home: home)
            return [summary.installTitle, summary.canUninstall ? "Uninstall" : nil].compactMap { $0 }
        }
        XCTAssertEqual(buttons(.notInstalled), ["Install"])
        XCTAssertEqual(buttons(.installed), ["Uninstall"])
        XCTAssertEqual(buttons(.outdated), ["Update", "Uninstall"])
        XCTAssertEqual(buttons(.foreign(target: "/x")), ["Install"])
        XCTAssertEqual(buttons(.streamDeckMissing), [])
        XCTAssertEqual(buttons(.unavailable(reason: "x")), [])
        XCTAssertEqual(StreamDeckPluginPresentation.summary(.foreign(target: "/Users/me/dev"), home: home).detail,
                       "Links to ~/dev. Install replaces the link.")
        XCTAssertEqual(StreamDeckPluginPresentation.resultMessage(.install, restart: .restarted),
                       "Installed the Stream Deck plugin and restarted Stream Deck.")
        XCTAssertEqual(StreamDeckPluginPresentation.resultMessage(.uninstall, restart: .failed),
                       "Removed the Stream Deck plugin. Quit and reopen Stream Deck to finish.")
    }
}
