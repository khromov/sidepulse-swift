import XCTest
@testable import SidePulseStreamDeck

final class ExecutableWatcherTests: XCTestCase {
    private var directory: URL!
    private var link: URL { directory.appendingPathComponent("link") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sp-watcher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try binary("old"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func binary(_ name: String, executable: Bool = true) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        return url
    }

    private func relink(to url: URL) throws {
        try? FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
    }

    func testReportsANewBinaryOnTheSecondCheck() throws {
        var watcher = ExecutableWatcher(path: link.path)
        XCTAssertFalse(watcher.wasReplaced())
        try relink(to: binary("new"))
        XCTAssertFalse(watcher.wasReplaced())
        XCTAssertTrue(watcher.wasReplaced())
    }

    /// Moving SidePulse.app keeps its inode, but the plugin's path to the CLI beside it is gone.
    func testReportsABinaryThatMoved() throws {
        var watcher = ExecutableWatcher(path: link.path)
        let moved = directory.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: directory.appendingPathComponent("old"), to: moved)
        XCTAssertFalse(watcher.wasReplaced())
        try relink(to: moved)
        XCTAssertFalse(watcher.wasReplaced())
        XCTAssertTrue(watcher.wasReplaced())
    }

    func testIgnoresAMissingOrUnrunnableBinary() throws {
        var watcher = ExecutableWatcher(path: link.path)
        try relink(to: directory.appendingPathComponent("gone"))
        XCTAssertFalse(watcher.wasReplaced())
        XCTAssertFalse(watcher.wasReplaced())
        try relink(to: binary("partial", executable: false))
        XCTAssertFalse(watcher.wasReplaced())
        XCTAssertFalse(watcher.wasReplaced())
    }

    func testStartsWatchingOnceTheLinkExists() throws {
        var watcher = ExecutableWatcher(path: directory.appendingPathComponent("later").path)
        XCTAssertFalse(watcher.wasReplaced())
        _ = try binary("later")
        XCTAssertFalse(watcher.wasReplaced())
        XCTAssertFalse(watcher.wasReplaced())
    }
}
