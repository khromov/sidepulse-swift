import Foundation
import XCTest
@testable import SidePulseCLI
import SidePulseCore

final class CLIStorageTests: XCTestCase {
    private final class Card: @unchecked Sendable {
        var status: StorageStatus? = StorageStatus(saved: .on, active: .on)
        var sent: [String] = []

        var channel: LedChannel {
            LedChannel(send: { program, _, _, _ in self.sent.append(program); return 1 }, showing: { _ in nil }, storage: { _, change in
                if let change { self.status?.saved = change }
                return self.status
            })
        }
    }

    private var harness: CLIHarness!
    private var mounts: URL!
    private var card: Card!

    override func setUp() {
        super.setUp()
        mounts = CLIHarness.makeShortTempDir()
        card = Card()
        harness = CLIHarness(variables: ["SIDEPULSE_MOUNT_ROOTS": mounts.path])
        harness.env.channel = card.channel
    }

    override func tearDown() {
        harness = nil
        try? FileManager.default.removeItem(at: mounts)
        super.tearDown()
    }

    private func addPro(_ version: String = "1.1.18") -> URL {
        let volume = mounts.appendingPathComponent("SidePulse", isDirectory: true)
        try? FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        try? Data("release_version \(version)\nserial SPP-1\n".utf8).write(to: volume.appendingPathComponent("STATUS.TXT"))
        try? Data("boot".utf8).write(to: volume.appendingPathComponent("LEDS.LED"))
        try? Data(count: 9728).write(to: volume.appendingPathComponent("setup.html"))
        return volume
    }

    private var savedReadOnly: Bool { SettingsStore(url: harness.paths.settingsFile).load().proReadOnly }

    func testStatusChangesNothing() {
        let volume = addPro()
        XCTAssertEqual(harness.run(["storage", "status"]), 0)
        XCTAssertEqual(harness.stdout.text, "SidePulse Pro (\(volume.path), serial SPP-1): Card is writable\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.paths.settingsFile.path))
        XCTAssertEqual(harness.run(["storage", "status", "--json"]), 0)
        XCTAssertTrue(harness.stdout.text.contains(#""reinsert_required": false"#), harness.stdout.text)
    }

    /// Changing only the card would let a running app switch it back.
    func testChangesTheCardAndTheSetting() {
        _ = addPro()
        harness.app.running = true
        harness.app.replies["reload-settings"] = Data("ok".utf8)
        XCTAssertEqual(harness.run(["storage", "on"]), 0)
        XCTAssertFalse(savedReadOnly)
        XCTAssertEqual(harness.run(["storage", "readonly"]), 0)
        XCTAssertTrue(savedReadOnly)
        XCTAssertEqual(card.status?.saved, .readonly)
        XCTAssertEqual(harness.app.requests, ["reload-settings", "reload-settings"])
        XCTAssertTrue(harness.stdout.text.hasSuffix("Card becomes read-only when reinserted\n"), harness.stdout.text)
        XCTAssertEqual(harness.stderr.text, "")
    }

    func testOldFirmwareIsSentToTheUpgrade() {
        for (version, status) in [("1.0.5", card.status), ("1.1.17", nil)] {
            let volume = addPro(version)
            card.status = status
            XCTAssertEqual(harness.run(["storage", "on"]), 1)
            XCTAssertTrue(savedReadOnly, "a failed change leaves the app's setting alone")
            XCTAssertTrue(harness.stderr.text.contains("firmware \(version) cannot make the card read-only. "
                + "Run `sidepulse firmware upgrade --device \(volume.path)`."), harness.stderr.text)
        }
    }

    func testUsageAndMissingDevice() {
        XCTAssertEqual(harness.run(["storage"]), 2)
        XCTAssertEqual(harness.run(["storage", "off"]), 2)
        XCTAssertEqual(harness.run(["storage", "status"]), 1)
    }

    func testWriteLeavesTheCardAlone() throws {
        let volume = addPro(), file = volume.appendingPathComponent("LEDS.LED")
        XCTAssertEqual(harness.run(["write", "#FF0000"]), 0)
        XCTAssertEqual(harness.stdout.text, "Sent 7 bytes to \(volume.path) through setup.html\n")
        XCTAssertEqual(harness.run(["leds", "--once", "--device", volume.path]), 0, harness.stdout.text)
        XCTAssertEqual(card.sent.count, 2)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "boot")

        _ = addPro("1.0.5")
        XCTAssertEqual(harness.run(["write", "#FF0000"]), 0)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "#FF0000")
        XCTAssertTrue(harness.stderr.text.contains("warning: Firmware 1.0.5 is too old"), harness.stderr.text)
        XCTAssertEqual(card.sent.count, 2)
    }
}
