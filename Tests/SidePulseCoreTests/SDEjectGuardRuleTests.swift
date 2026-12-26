import XCTest
@testable import SidePulseCore

final class SDEjectGuardRuleTests: XCTestCase {
    func testDiskDaemonPidMustBeAlive() throws {
        let root = IPCTestSupport.makeShortTempDir()
        defer { IPCTestSupport.remove(root) }
        let file = root.appendingPathComponent("daemon.pid")
        XCTAssertNil(DiskArbitrationDaemon.pid(file: file.path))
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.run()
        child.waitUntilExit()
        for (text, expected) in [("\(getpid())\n", getpid()), ("1", 1), ("\(child.processIdentifier)", nil), ("x", nil), ("-1", nil)]
            as [(String, pid_t?)] {
            try Data(text.utf8).write(to: file)
            XCTAssertEqual(DiskArbitrationDaemon.pid(file: file.path), expected, text)
        }
    }

    /// The same test as the Python helper's `is_builtin_sd`: a substring match, case-sensitive.
    func testMatchesTheBuiltInSDReader() {
        let matches: [(String?, String?)] = [
            ("Secure Digital", nil), (nil, "SDXC Reader"), ("Secure Digital", "APPLE SD Card Reader"),
            ("USB", "Built In SDXC Reader"),
        ]
        let others: [(String?, String?)] = [
            (nil, nil), ("USB", "Flash Disk"), ("secure digital", "sdxc reader"), ("Disk Image", "SidePulse Pro"),
            ("PCI-Express", "APPLE SSD AP1024Z"),
        ]
        for (deviceProtocol, model) in matches {
            XCTAssertTrue(SDEjectGuardRule.isBuiltInSDReader(deviceProtocol: deviceProtocol, model: model), "\(deviceProtocol ?? "nil") \(model ?? "nil")")
        }
        for (deviceProtocol, model) in others {
            XCTAssertFalse(SDEjectGuardRule.isBuiltInSDReader(deviceProtocol: deviceProtocol, model: model), "\(deviceProtocol ?? "nil") \(model ?? "nil")")
        }
    }
}
