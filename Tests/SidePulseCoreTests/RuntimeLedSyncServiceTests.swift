import Darwin
import Foundation
import Synchronization
import XCTest
@testable import SidePulseCore

private final class SettingsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SidePulseSettings
    /// Runs outside the lock so a test can stall a sync mid-flight.
    var onRead: (@Sendable () -> Void)?

    init(_ settings: SidePulseSettings = SidePulseSettings()) { current = settings }

    var value: SidePulseSettings {
        get {
            onRead?()
            lock.lock(); defer { lock.unlock() }
            return current
        }
        set { lock.lock(); current = newValue; lock.unlock() }
    }

    func update(_ body: (inout SidePulseSettings) -> Void) {
        lock.lock(); body(&current); lock.unlock()
    }
}

private extension DispatchQueue {
    static var currentLabel: String { String(cString: __dispatch_queue_get_label(nil)) }
}

final class RuntimeLedSyncServiceTests: XCTestCase {
    private var world: RuntimeWorld!
    private var box: SettingsBox!
    private var logs: RuntimeInbox<String>!

    override func setUp() {
        super.setUp()
        world = RuntimeWorld()
        box = SettingsBox()
        logs = RuntimeInbox()
    }

    override func tearDown() {
        world.tearDown()
        super.tearDown()
    }

    private func makeService(dryRun: Bool = false, keepalive: KeepaliveReader = KeepaliveReader(),
                             clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                             now: @escaping @Sendable () -> Date = { Date() },
                             writer: @escaping LedSyncService.FileWriter = LedSyncService.fileWriter,
                             channel: LedChannel = .live, managesStorage: Bool = false,
                             readFirmware: @escaping @Sendable (URL) throws -> FirmwareInfo = { try FirmwareInfo.read(volume: $0) },
                             stallNotice: TimeInterval = 2) -> LedSyncService {
        let box = self.box!
        let logs = self.logs!
        return LedSyncService(settings: { box.value }, roots: [world.mounts], dryRun: dryRun,
                              log: { logs.append($0) }, keepalive: keepalive, clock: clock, now: now, writeFile: writer,
                              channel: channel, managesStorage: managesStorage,
                              readFirmware: readFirmware, stallNotice: stallNotice)
    }

    // MARK: Dark Hours

    func testDarkHoursTurnAgentDevicesOffAndBackOn() {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro", content: "mine")
        let time = Mutex(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 5))!)
        box.update {
            $0.darkHours.enabled = true
            $0.darkHours.allowWaiting = true
            $0.setDisplay(.manual, forDevice: self.world.deviceID("SidePulsePro"))
            $0.setBrightness(128, forDevice: self.world.deviceID("PulseDot"))
        }
        let service = makeService(now: { time.withLock { $0 } })
        service.pollDevices()
        service.syncNow(mode: .working)
        XCTAssertEqual(world.program("PulseDot"), "brightness 128\noff")
        XCTAssertEqual(world.program("SidePulsePro"), "mine", "a Manual device is never touched")
        service.syncNow(mode: .waitingForInput)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.waitingForInput, ledCount: 2, brightness: 128))
        service.syncNow(mode: .blockedError)
        XCTAssertEqual(world.program("PulseDot"), "brightness 128\noff")

        service.preview(animationID: "kitt", seconds: 0.05)
        XCTAssertFalse(service.isPreviewing)
        time.withLock { $0.addTimeInterval(2 * 3600) }
        service.syncNow(mode: .blockedError)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.blockedError, ledCount: 2, brightness: 128))
    }

    // MARK: Read-only channel

    /// A Pro whose `setup.html` answers.
    private final class FakePro: @unchecked Sendable {
        private let lock = NSLock()
        private var programs: [String] = []
        private var last: UInt32?
        private var modes: [StorageMode] = []
        private var status: StorageStatus? = StorageStatus(saved: .on, active: .on)
        private var error: Error?
        private var hook: (() -> Void)?
        private var storageHook: (() -> Void)?

        private func locked<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }
        var sent: [String] { locked { programs } }
        var modesSet: [StorageMode] { locked { modes } }
        /// Losing power forgets the last transfer.
        func restart() { locked { last = nil } }
        func fail(_ error: Error?) { locked { self.error = error } }
        func beforeSend(_ body: @escaping () -> Void) { locked { hook = body } }
        func beforeStorage(_ body: @escaping () -> Void) { locked { storageHook = body } }
        func dropStorageSupport() { locked { status = nil } }

        var channel: LedChannel {
            LedChannel(send: { program, _, replacing, shouldSend in
                self.locked { defer { self.hook = nil }; return self.hook }?()
                guard shouldSend(), replacing == nil || self.locked({ self.last }) == replacing else { return nil }
                return try self.locked {
                    if let error = self.error { throw error }
                    self.programs.append(program)
                    self.last = UInt32(self.programs.count + self.modes.count)
                    return self.last
                }
            }, showing: { _ in
                try self.locked {
                    if let error = self.error { throw error }
                    return self.last
                }
            }, storage: { _, change in
                self.locked { defer { self.storageHook = nil }; return self.storageHook }?()
                return self.locked {
                    guard self.status != nil, let change else { return self.status }
                    self.modes.append(change)
                    self.last = nil
                    self.status?.saved = change
                    return self.status
                }
            })
        }
    }

    private func addPro(_ version: String = "1.1.18", controlFile: Bool = true) throws {
        let volume = world.addDevice("SidePulse")
        try "release_version \(version)\nserial SPP-1\n".write(to: volume.appendingPathComponent("STATUS.TXT"), atomically: false, encoding: .utf8)
        if controlFile { try Data(count: 9728).write(to: volume.appendingPathComponent("setup.html")) }
    }

    /// Regression: after the Mac slept, writing to the card failed with EIO until it was remounted.
    func testAProIsDrivenWithoutWritingToItsCard() throws {
        try addPro()
        let pro = FakePro(), id = world.deviceID("SidePulse")
        let service = makeService(channel: pro.channel)
        service.pollDevices()
        let working = RuntimePrograms.expected(.working, ledCount: 8)
        XCTAssertEqual(service.syncNow(mode: .working)[id]?.changed, true)
        XCTAssertEqual(service.syncNow(mode: .working)[id]?.changed, false)
        XCTAssertEqual(pro.sent, [working])

        pro.restart()
        service.syncNow(mode: .working)
        XCTAssertEqual(pro.sent, [working, working], "a card that lost power gets its program again")

        world.overwrite("SidePulse", with: "#FF00FF pulse")
        service.syncNow(mode: .working)
        XCTAssertEqual(pro.sent.count, 3, "so does one that something else wrote to")
        XCTAssertEqual(world.program("SidePulse"), "#FF00FF pulse", "the card itself is never written")

        service.preview(animationID: "kitt", seconds: 0)
        service.waitUntilIdle()
        XCTAssertEqual(pro.sent.count, 5)
        XCTAssertEqual(pro.sent.last, working, "the preview's own program does not count as current")

        box.update { $0.setDisplay(.manual, forDevice: id) }
        XCTAssertTrue(try clear(service, id))
        XCTAssertEqual(pro.sent.last, "off")
    }

    func testManualClearLeavesAProgramFromElsewhere() throws {
        try addPro()
        let pro = FakePro(), id = world.deviceID("SidePulse")
        let service = makeService(channel: pro.channel)
        service.pollDevices()
        service.syncNow(mode: .working)
        _ = try pro.channel.send("#FF00FF", world.mounts, nil) { true }
        box.update { $0.setDisplay(.manual, forDevice: id) }
        XCTAssertFalse(try clear(service, id))
        XCTAssertEqual(pro.sent.last, "#FF00FF")

        let file = world.target("SidePulse").path, time = [FileAttributeKey.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)]
        try FileManager.default.setAttributes(time, ofItemAtPath: file)
        box.update { $0.setDisplay(.agent, forDevice: id) }
        service.syncNow(mode: .working)
        world.overwrite("SidePulse", with: "mine")
        try FileManager.default.setAttributes(time, ofItemAtPath: file)
        box.update { $0.setDisplay(.manual, forDevice: id) }
        XCTAssertFalse(try clear(service, id), "same size and time as the \"boot\" it replaced")
    }

    /// Regression: the check and the `off` were two transfers, so a program sent in between was lost.
    func testManualClearLeavesAProgramSentMeanwhile() throws {
        try addPro()
        let pro = FakePro(), id = world.deviceID("SidePulse")
        let service = makeService(channel: pro.channel)
        service.pollDevices()
        service.syncNow(mode: .working)
        box.update { $0.setDisplay(.manual, forDevice: id) }
        pro.beforeSend { _ = try? pro.channel.send("#FF00FF", URL(fileURLWithPath: "/"), nil) { true } }
        XCTAssertFalse(try clear(service, id))
        XCTAssertEqual(pro.sent.last, "#FF00FF")

        box.update { $0.setDisplay(.agent, forDevice: id) }
        service.syncNow(mode: .working)
        box.update { $0.setDisplay(.manual, forDevice: id) }
        pro.fail(LedError.writeFailed("no answer"))
        XCTAssertThrowsError(try clear(service, id), "a failure is not mistaken for someone else's program")
    }

    func testABusyChannelIsNotTakenForARestart() throws {
        try addPro()
        let pro = FakePro(), id = world.deviceID("SidePulse")
        let service = makeService(channel: pro.channel)
        service.pollDevices()
        service.syncNow(mode: .working)
        pro.fail(ReadChannel.Busy(path: "setup.html"))
        XCTAssertNil(service.syncNow(mode: .working)[id]?.error)
        XCTAssertNotNil(service.syncNow(mode: .completed)[id]?.error)
        pro.fail(nil)
        XCTAssertEqual(pro.sent.count, 1)
    }

    /// Regression: a firmware transfer by the CLI held up every other device, and the LEDs were still on when the Mac slept.
    func testALockedProDoesNotHoldUpOtherDevices() throws {
        try addPro()
        world.addDevice("PulseDot")
        let service = makeService(channel: .runtime)
        service.pollDevices()
        try UncachedFile.reading(ReadChannel.file(onVolume: world.mounts.appendingPathComponent("SidePulse"))) { file in
            XCTAssertTrue(try file.lock(timeout: 0))
            let start = Date()
            service.syncNow(mode: .working)
            XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.working, ledCount: 2))
            XCTAssertTrue(service.turnOffForSleep(timeout: 2))
            XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)
        }
    }

    func testAHoldCoversTheStorageModeToo() throws {
        try addPro()
        let pro = FakePro(), id = world.deviceID("SidePulse")
        let service = makeService(channel: pro.channel, managesStorage: true, stallNotice: 0.05)
        service.pollDevices()
        XCTAssertTrue(runtimeWait { self.deviceInfos(service).first?.firmware != nil })
        service.waitUntilIdle()
        let started = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        pro.beforeStorage { started.signal(); go.wait() }
        service.requestSync(mode: .working)
        XCTAssertEqual(started.wait(timeout: .now() + 3), .success)
        runtimeSpin(0.1)
        XCTAssertEqual(deviceInfos(service).first?.lastError, LedSyncService.waitingForPermissionMessage)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { go.signal() }
        XCTAssertTrue(service.hold(deviceID: id))
        XCTAssertEqual(pro.modesSet, [.readonly], "the hold waited for it")
        box.update { $0.proReadOnly = false }
        service.syncNow(mode: .completed)
        XCTAssertEqual(pro.modesSet, [.readonly])
    }

    func testAChannelFailureNeverFallsBackToTheCard() throws {
        try addPro()
        let pro = FakePro(), id = world.deviceID("SidePulse")
        pro.fail(LedError.writeFailed("no answer"))
        let service = makeService(channel: pro.channel)
        service.pollDevices()
        XCTAssertEqual(service.syncNow(mode: .working)[id]?.error, "no answer")
        XCTAssertEqual(world.program("SidePulse"), "boot")
        pro.fail(nil)
        XCTAssertNil(service.syncNow(mode: .completed)[id]?.error)
        XCTAssertEqual(world.program("SidePulse"), "boot")
    }

    func testAnUnreadableStatusIsAnErrorRatherThanAWrite() throws {
        try addPro()
        let service = makeService(channel: FakePro().channel, readFirmware: { _ in throw LedError.writeFailed("I/O error") })
        service.pollDevices()
        XCTAssertEqual(service.syncNow(mode: .working)[world.deviceID("SidePulse")]?.error, "I/O error")
        XCTAssertEqual(world.program("SidePulse"), "boot")

        try Data().write(to: world.mounts.appendingPathComponent("SidePulse/STATUS.TXT"))
        let garbled = makeService(channel: FakePro().channel)
        garbled.pollDevices()
        XCTAssertNotNil(garbled.syncNow(mode: .working)[world.deviceID("SidePulse")]?.error)
        XCTAssertEqual(world.program("SidePulse"), "boot")
    }

    func testOldFirmwareAndMissingControlFilesStillGetTheFile() throws {
        for (version, controlFile) in [("1.0.5", true), ("1.1.18", false)] {
            try addPro(version, controlFile: controlFile)
            let pro = FakePro()
            let service = makeService(channel: pro.channel, managesStorage: true)
            service.pollDevices()
            service.syncNow(mode: .working)
            XCTAssertEqual(world.program("SidePulse"), RuntimePrograms.expected(.working, ledCount: 8), version)
            XCTAssertEqual(pro.sent, [])
            XCTAssertEqual(pro.modesSet, [])
            XCTAssertTrue(runtimeWait { self.logs.items.contains { $0.contains("runs firmware \(version)") } })
            world.removeDevice("SidePulse")
        }
        XCTAssertTrue(runtimeWait { self.logs.items.contains { $0.contains("Firmware 1.0.5 is too old") } }, "\(logs.items)")
    }

    func testTheCardFollowsTheReadOnlySetting() throws {
        try addPro()
        let pro = FakePro(), id = world.deviceID("SidePulse")
        box.update { $0.setDisplay(.manual, forDevice: id) }
        let service = makeService(channel: pro.channel, managesStorage: true)
        service.pollDevices()
        XCTAssertTrue(runtimeWait { self.deviceInfos(service).first?.firmware != nil })
        _ = service.checkDeviceStatus()
        service.syncNow(mode: .working)
        service.syncNow(mode: .completed)
        service.waitUntilIdle()
        XCTAssertEqual(pro.modesSet, [.readonly], "Manual devices too, and only once")
        XCTAssertEqual(deviceInfos(service).first?.storage, StorageStatus(saved: .readonly, active: .on))
        XCTAssertTrue(service.checkDeviceStatus(), "an open menu refreshes")

        box.update { $0.proReadOnly = false }
        service.syncNow(mode: .working)
        XCTAssertEqual(pro.modesSet, [.readonly, .on])
        XCTAssertEqual(pro.sent, [])
    }

    func testTheCardIsSwitchedAsSoonAsItsFirmwareIsKnown() throws {
        try addPro()
        let pro = FakePro(), known = DispatchSemaphore(value: 0)
        let service = makeService(channel: pro.channel, managesStorage: true, readFirmware: { root in
            guard !Thread.isMainThread, DispatchQueue.currentLabel == "sidepulse.leds.firmware" else { return try FirmwareInfo.read(volume: root) }
            known.wait()
            return try FirmwareInfo.read(volume: root)
        })
        service.pollDevices()
        service.syncNow(mode: .working)
        XCTAssertEqual(pro.modesSet, [])
        known.signal()
        XCTAssertTrue(runtimeWait { pro.modesSet == [.readonly] && pro.sent.count == 2 }, "without waiting for the next sync")
    }

    func testStorageIsLeftAloneWithoutSupportOrInOneShotCommands() throws {
        try addPro("1.1.17")
        let old = FakePro(), oneShot = FakePro()
        old.dropStorageSupport()
        for (pro, manages) in [(old, true), (oneShot, false)] {
            let service = makeService(channel: pro.channel, managesStorage: manages)
            service.pollDevices()
            XCTAssertTrue(runtimeWait { self.deviceInfos(service).first?.firmware != nil })
            service.syncNow(mode: .working)
            XCTAssertEqual(pro.modesSet, [])
            XCTAssertEqual(pro.sent.count, 1)
            XCTAssertNil(deviceInfos(service).first?.storage)
        }
    }

    // MARK: Firmware updates

    func testAHeldDeviceGetsNoWritesUntilItHasRestarted() {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro")
        let uptime = Mutex(100.0)
        let service = makeService(clock: { uptime.withLock { $0 } })
        service.pollDevices()
        service.syncNow(mode: .working)
        XCTAssertTrue(service.hold(deviceID: world.deviceID("PulseDot")))
        service.syncNow(mode: .completed)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.working, ledCount: 2))
        XCTAssertEqual(world.program("SidePulsePro"), RuntimePrograms.expected(.completed, ledCount: 8), "other devices carry on")
        service.releaseHold(deviceID: world.deviceID("PulseDot"), after: 10)
        uptime.withLock { $0 = 109 }
        service.syncNow(mode: .completed)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.working, ledCount: 2))
        uptime.withLock { $0 = 110 }
        service.syncNow(mode: .completed)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.completed, ledCount: 2))
    }

    /// Regression: the version was read once per mount, so an upgrade without a remount never showed.
    func testFirmwareIsReadAgainAfterAnUpgradeWithoutARemount() throws {
        let status = world.addDevice("SidePulsePro").appendingPathComponent("STATUS.TXT")
        func report(_ version: String) throws {
            try "release_version \(version)\nserial SP-1\n".write(to: status, atomically: false, encoding: .utf8)
        }
        let uptime = Mutex(1000.0), reads = Mutex(0), id = world.deviceID("SidePulsePro")
        try report("1.1.17")
        let service = makeService(clock: { uptime.withLock { $0 } }, readFirmware: {
            reads.withLock { $0 += 1 }
            return try FirmwareInfo.read(volume: $0)
        })
        let settings = box.value
        func version() -> String? { service.deviceInfos(settings: settings).first?.firmware?.version }
        func poll(at time: Double, expecting count: Int) {
            uptime.withLock { $0 = time }
            service.pollDevices()
            XCTAssertTrue(runtimeWait { reads.withLock { $0 } >= count }, "read \(count) at \(time)")
            runtimeSpin(0.02)
            XCTAssertEqual(reads.withLock { $0 }, count, "at \(time)")
        }
        poll(at: 1000, expecting: 1)
        poll(at: 5000, expecting: 1)
        XCTAssertTrue(service.hold(deviceID: id))
        service.releaseHold(deviceID: id, after: 10)
        poll(at: 5009, expecting: 1)
        poll(at: 5010, expecting: 2)
        XCTAssertEqual(version(), "1.1.17", "still applying; the known version stays up")
        try report("1.1.18")
        poll(at: 5020, expecting: 3)
        XCTAssertEqual(version(), "1.1.18")
        poll(at: 5040, expecting: 3)
    }

    /// Returns whether the Manual clear wrote.
    private func clear(_ service: LedSyncService, _ deviceID: String) throws -> Bool {
        let outcome = RuntimeInbox<Result<Bool, Error>>()
        service.clearManualDevice(deviceID: deviceID) { outcome.append($0) }
        XCTAssertTrue(service.waitUntilIdle())
        return try XCTUnwrap(outcome.items.first).get()
    }

    private func deviceInfos(_ service: LedSyncService) -> [DeviceInfo] {
        service.deviceInfos(settings: box.value)
    }

    // MARK: syncNow

    func testSyncNowWritesPerDeviceProgramsWithLedCountAndBrightness() throws {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro")
        box.update { $0.setBrightness(128, forDevice: world.deviceID("SidePulsePro")) }
        let service = makeService()
        XCTAssertTrue(service.pollDevices())
        XCTAssertEqual(service.connectedDevices.map(\.id).sorted(),
                       [world.deviceID("PulseDot"), world.deviceID("SidePulsePro")])

        let results = service.syncNow(mode: .working)
        XCTAssertEqual(Set(results.keys), [world.deviceID("PulseDot"), world.deviceID("SidePulsePro")])
        let dot = RuntimePrograms.expected(.working, ledCount: 2)
        let pro = RuntimePrograms.expected(.working, ledCount: 8, brightness: 128)
        XCTAssertNotEqual(dot, RuntimePrograms.expected(.working, ledCount: 8), "Dot and Pro use different variants")
        XCTAssertTrue(pro.hasPrefix("brightness 128\n"), pro)
        XCTAssertEqual(world.program("PulseDot"), dot)
        XCTAssertEqual(world.program("SidePulsePro"), pro)
        XCTAssertEqual(results[world.deviceID("PulseDot")], LedSyncResult(changed: true, program: dot, target: world.target("PulseDot")))

        // Tool Running shows the same program as Working, so the write is deduped.
        let again = service.syncNow(mode: .toolRunning)
        XCTAssertEqual(again[world.deviceID("PulseDot")]?.changed, false)
        world.overwrite("PulseDot", with: "off")
        XCTAssertEqual(service.syncNow(mode: .working)[world.deviceID("PulseDot")]?.changed, true)
        XCTAssertEqual(world.program("PulseDot"), dot)

        service.syncNow(mode: .waitingForInput)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.waitingForInput, ledCount: 2))
        service.syncNow(mode: .completed)
        XCTAssertEqual(world.program("SidePulsePro"), RuntimePrograms.expected(.completed, ledCount: 8, brightness: 128))
    }

    func testSyncNowSkipsManualDevices() {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro")
        box.update { $0.setDisplay(.manual, forDevice: world.deviceID("PulseDot")) }
        let service = makeService()
        service.pollDevices()

        let results = service.syncNow(mode: .working)
        XCTAssertEqual(Array(results.keys), [world.deviceID("SidePulsePro")])
        XCTAssertEqual(world.program("PulseDot"), "boot", "Manual devices are never written")

        box.update { $0.setDisplay(.agent, forDevice: world.deviceID("PulseDot")) }
        service.syncNow(mode: .completed)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.completed, ledCount: 2))
    }

    func testDryRunNeverWritesOrReadsTheDevices() {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro")
        let reads = RuntimeInbox<String>()
        let service = makeService(dryRun: true, keepalive: KeepaliveReader(interval: 60) { reads.append($0.path) },
                                  readFirmware: { reads.append($0.path); throw FirmwareError("unexpected read") })
        service.pollDevices()
        let result = service.syncNow(mode: .working)[world.deviceID("PulseDot")]
        XCTAssertEqual(result?.changed, true)
        XCTAssertEqual(result?.program, RuntimePrograms.expected(.working, ledCount: 2))
        box.update { $0.setDisplay(.manual, forDevice: world.deviceID("PulseDot")) }
        XCTAssertEqual(try clear(service, world.deviceID("PulseDot")), false)
        box.update { $0.setDisplay(.agent, forDevice: world.deviceID("PulseDot")) }
        service.preview(animationID: "kitt", seconds: 0)
        service.waitUntilIdle()
        XCTAssertEqual(world.program("PulseDot"), "boot")
        service.pokeKeepalive()
        runtimeSpin(0.1)
        XCTAssertEqual(reads.items, [])
    }

    /// Regression: the USB Dot got keepalive I/O every minute it does not need.
    func testKeepaliveReadsConnectedEightLedDevices() throws {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro")
        world.addDevice("NO NAME")
        box.update { $0.setDisplay(.manual, forDevice: world.deviceID("SidePulsePro")) }
        let read = RuntimeInbox<String>()
        let reader = KeepaliveReader(interval: 60) { read.append($0.path) }
        let service = makeService(keepalive: reader)
        service.pollDevices()
        service.syncNow(mode: .working)
        XCTAssertTrue(reader.waitForPendingReads())
        // Manual Pros are kept awake too (the SD reader powers down any idle card);
        // Dots sit on USB and are left alone.
        XCTAssertEqual(Set(read.items), [world.mounts.appendingPathComponent("NO NAME/STATUS.TXT").path,
                                         world.mounts.appendingPathComponent("SidePulsePro/STATUS.TXT").path])
        service.pokeKeepalive()
        XCTAssertTrue(reader.waitForPendingReads())
        XCTAssertEqual(read.count, 2, "rate limited to once a minute")

        let pro = world.mounts.appendingPathComponent("SidePulsePro")
        try "release_version 1.1.0\n".write(to: pro.appendingPathComponent("STATUS.TXT"), atomically: false, encoding: .utf8)
        let realReader = KeepaliveReader()
        let real = makeService(keepalive: realReader)
        real.pollDevices()
        real.pokeKeepalive()
        XCTAssertTrue(realReader.waitForPendingReads())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pro.path).sorted(), ["LEDS.LED", "STATUS.TXT"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: world.mounts.appendingPathComponent("PulseDot").path),
                       ["LEDS.LED"])
    }

    // MARK: Coalescing

    func testRequestSyncCoalescesToTheLatestMode() {
        world.addDevice("PulseDot")
        let service = makeService()
        service.pollDevices()
        let gate = DispatchSemaphore(value: 0)
        service.ioQueue.async { gate.wait() }
        let modes: [AgentMode] = [.working, .waitingForInput, .toolRunning, .idleReady]
        for index in 0..<199 { service.requestSync(mode: modes[index % modes.count]) }
        service.requestSync(mode: .completed)
        gate.signal()
        XCTAssertTrue(service.waitUntilIdle())
        XCTAssertEqual(service.syncPassCount, 1)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.completed, ledCount: 2))
    }

    /// Deliberate deviation from Python, which dropped a request made while a sync was in flight.
    func testRequestDuringInFlightSyncRunsAgain() {
        world.addDevice("PulseDot")
        let service = makeService()
        service.pollDevices()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let stalled = RuntimeInbox<Bool>()
        box.onRead = {
            // Stall only the first sync pass, which runs on the I/O queue.
            guard stalled.count == 0, !Thread.isMainThread else { return }
            stalled.append(true)
            entered.signal()
            release.wait()
        }
        service.requestSync(mode: .working)
        XCTAssertEqual(entered.wait(timeout: .now() + 3), .success)
        service.requestSync(mode: .waitingForInput)
        service.requestSync(mode: .completed)
        release.signal()
        XCTAssertTrue(runtimeWait { self.world.program("PulseDot") == RuntimePrograms.expected(.completed, ledCount: 2) })
        service.waitUntilIdle()
        XCTAssertEqual(service.syncPassCount, 2)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.completed, ledCount: 2))
    }

    // MARK: Devices

    func testPollDevicesReportsChangesAndResetsChangedDevices() {
        let service = makeService()
        XCTAssertFalse(service.pollDevices(), "nothing connected, nothing changed")
        world.addDevice("PulseDot")
        XCTAssertTrue(service.pollDevices())
        XCTAssertFalse(service.pollDevices())
        service.syncNow(mode: .working)
        let program = RuntimePrograms.expected(.working, ledCount: 2)
        XCTAssertEqual(world.program("PulseDot"), program)
        XCTAssertTrue(logs.items.contains { $0.hasPrefix("devices: connected SidePulse Dot") }, "\(logs.items)")

        // A replugged card's controller was reset, so it is written again even if it holds the same program.
        world.removeDevice("PulseDot")
        XCTAssertTrue(service.pollDevices())
        XCTAssertEqual(service.connectedDevices, [])
        XCTAssertTrue(logs.items.contains("devices: disconnected \(world.deviceID("PulseDot"))"), "\(logs.items)")
        world.addDevice("PulseDot", content: program)
        XCTAssertTrue(service.pollDevices())
        XCTAssertEqual(service.syncNow(mode: .working)[world.deviceID("PulseDot")]?.changed, true)

        // A name-matched folder without LEDS.LED is a device too.
        world.addDevice("SidePulsePro", content: nil)
        XCTAssertTrue(service.pollDevices())
        service.syncNow(mode: .working)
        XCTAssertEqual(world.program("SidePulsePro"), RuntimePrograms.expected(.working, ledCount: 8))
    }

    func testDeviceInfosMergeRememberedAndConnectedWithDistinctNames() {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro")
        let dotID = world.deviceID("PulseDot")
        box.update { settings in
            settings.devices = [
                DeviceSettings(id: "/Volumes/PulseDot 1", name: "SidePulse Dot", path: "/Volumes/PulseDot 1",
                               display: .manual, brightness: 40),
                DeviceSettings(id: dotID, name: "SidePulse Dot", path: dotID, display: .agent, brightness: 25),
                DeviceSettings(id: "/Volumes/Old Pro", name: "SidePulse Pro", path: "/Volumes/Old Pro",
                               display: .agent, brightness: 300),
                DeviceSettings(id: "/Volumes/Another", name: "Another", path: "/Volumes/Another",
                               display: .agent, brightness: 255),
            ]
        }
        let service = makeService()
        service.pollDevices()
        let infos = deviceInfos(service)
        XCTAssertEqual(infos.map(\.name), ["SidePulse Dot", "SidePulse Pro", "Another", "SidePulse Dot (PulseDot 1)",
                                           "SidePulse Pro (Old Pro)"])
        XCTAssertEqual(infos.map(\.connected), [true, true, false, false, false])
        XCTAssertEqual(infos[0].id, dotID)
        XCTAssertEqual(infos[0].brightness, 25)
        XCTAssertEqual(infos[0].ledCount, 2)
        XCTAssertEqual(infos[0].target, world.target("PulseDot"))
        XCTAssertEqual(infos[1].ledCount, 8)
        XCTAssertEqual(infos[1].brightness, 255, "never-seen devices default to full brightness")
        XCTAssertEqual(infos[3].display, .manual)
        XCTAssertEqual(infos[3].ledCount, 2)
        XCTAssertEqual(infos[3].target.path, "/Volumes/PulseDot 1/LEDS.LED")
        XCTAssertEqual(infos[4].brightness, 255, "clamped")
        XCTAssertEqual(Set(infos.map(\.name)).count, infos.count)

        world.addDevice("PulseDot 1")
        service.pollDevices()
        let names = deviceInfos(service).filter(\.connected).map(\.name)
        XCTAssertEqual(names, ["SidePulse Dot", "SidePulse Dot (PulseDot 1)", "SidePulse Pro"])
    }

    func testDisambiguationFallsBackToThePath() {
        func info(_ name: String, _ root: String) -> DeviceInfo {
            DeviceInfo(id: root, name: name, root: URL(fileURLWithPath: root), target: URL(fileURLWithPath: root + "/LEDS.LED"),
                       connected: true, display: .agent, brightness: 255, ledCount: 2)
        }
        let names = LedSyncService.disambiguated([
            info("SidePulse Dot", "/a/PulseDot"), info("SidePulse Dot", "/b/PulseDot"), info("SidePulse Dot", "/c/PulseDot"),
        ]).map(\.name)
        XCTAssertEqual(names, ["SidePulse Dot", "SidePulse Dot (PulseDot)", "SidePulse Dot (/c/PulseDot)"])
    }

    func testDeviceErrorsAreReportedAndLoggedOnce() throws {
        world.addDevice("PulseDot")
        let service = makeService()
        service.pollDevices()
        // Make the target unwritable: a directory named LEDS.LED.
        try FileManager.default.removeItem(at: world.target("PulseDot"))
        try FileManager.default.createDirectory(at: world.target("PulseDot"), withIntermediateDirectories: false)
        let result = service.syncNow(mode: .working)[world.deviceID("PulseDot")]
        XCTAssertNotNil(result?.error)
        XCTAssertEqual(deviceInfos(service).first?.lastError, result?.error)
        service.syncNow(mode: .working)
        XCTAssertEqual(logs.items.filter { $0.hasPrefix("leds: error") }.count, 1, "\(logs.items)")

        XCTAssertThrowsError(try clear(service, "/nope"))
    }

    /// Regression: a denied macOS permission showed only a raw EPERM.
    func testRefusedOpenNamesTheMacOSPrivacySettingAndLogsTheOriginalError() throws {
        world.addDevice("PulseDot")
        let refusal = "Could not open \(world.target("PulseDot").path): Operation not permitted"
        let service = makeService(writer: { _, _, _, _ in throw LedError.accessDenied(refusal) })
        service.pollDevices()

        let result = service.syncNow(mode: .working)[world.deviceID("PulseDot")]
        XCTAssertEqual(result?.error, LedSyncService.accessDeniedMessage)
        XCTAssertEqual(deviceInfos(service).first?.lastError, LedSyncService.accessDeniedMessage)
        service.syncNow(mode: .completed)
        XCTAssertEqual(logs.items.filter { $0.hasSuffix(refusal) }.count, 1, "\(logs.items)")
        XCTAssertEqual(world.program("PulseDot"), "boot")
    }

    /// Regression: a plain EACCES (a read-only file) also sent the user to the Privacy settings.
    func testReadOnlyFileIsAPlainWriteError() throws {
        world.addDevice("PulseDot")
        chmod(world.target("PulseDot").path, 0o444)
        defer { chmod(world.target("PulseDot").path, 0o644) }
        let service = makeService()
        service.pollDevices()

        let result = service.syncNow(mode: .working)[world.deviceID("PulseDot")]
        XCTAssertEqual(result?.error, "Could not open \(world.target("PulseDot").path): Permission denied")
        XCTAssertEqual(deviceInfos(service).first?.lastError, result?.error)
        XCTAssertEqual(world.program("PulseDot"), "boot")
    }

    /// Regression: while open() waited on the macOS permission prompt nothing
    /// showed, and the stale write then overwrote a device switched to Manual.
    func testWriteWaitingInOpenShowsAsWaitingAndSkipsADeviceThatBecameManual() {
        world.addDevice("PulseDot")
        let dot = world.deviceID("PulseDot")
        let gate = LedWriteGate()
        let service = makeService(writer: gate.writer, stallNotice: 0.2)
        service.pollDevices()
        XCTAssertFalse(service.checkDeviceStatus())

        gate.arm(.inOpen)
        service.requestSync(mode: .working)
        XCTAssertTrue(gate.waitForHeldWrite())
        XCTAssertTrue(runtimeWait { self.deviceInfos(service).first?.lastError == LedSyncService.waitingForPermissionMessage })
        XCTAssertTrue(service.checkDeviceStatus(), "the UI is told once")
        XCTAssertFalse(service.checkDeviceStatus())
        XCTAssertEqual(logs.items.filter { $0.contains("waiting for macOS permission?") }.count, 1, "\(logs.items)")

        // A write still blocked in open() is not waited for; it re-checks the settings once open() returns.
        box.update { $0.setDisplay(.manual, forDevice: dot) }
        XCTAssertTrue(service.waitForWrites(timeout: 0.1))
        gate.release()
        XCTAssertTrue(service.waitUntilIdle())
        XCTAssertEqual(world.program("PulseDot"), "boot")
        XCTAssertNil(deviceInfos(service).first?.lastError)
        XCTAssertTrue(service.checkDeviceStatus(), "the notice goes away")

        // Back to Agent: the declined write was not remembered, so it is written now.
        box.update { $0.setDisplay(.agent, forDevice: dot) }
        service.requestSync(mode: .working)
        XCTAssertTrue(service.waitUntilIdle())
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.working, ledCount: 2))
    }

    /// Regression: `reload-settings` for one device waited for a slow write to any other.
    func testWaitForWritesOnlyWaitsForTheNamedDevice() {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro")
        let gate = LedWriteGate()
        let service = makeService(writer: gate.writer)
        service.pollDevices()
        gate.arm(.afterCheck)
        service.requestSync(mode: .working)
        XCTAssertTrue(gate.waitForHeldWrite())
        defer { gate.release() }

        // Devices are synced in name order, so the Dot's write is the one held.
        XCTAssertFalse(service.waitForWrites(deviceID: world.deviceID("PulseDot"), timeout: 0.2))
        XCTAssertFalse(service.waitForWrites(timeout: 0.2), "no device named: every device")
        let started = Date()
        XCTAssertTrue(service.waitForWrites(deviceID: world.deviceID("SidePulsePro"), timeout: 2))
        XCTAssertTrue(service.waitForWrites(deviceID: "/Volumes/Never Seen", timeout: 2))
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
    }

    /// Regression: the Manual clear was written unconditionally, so once a stuck open() returned it
    /// could overwrite a program the user wrote meanwhile.
    func testManualClearWritesOffOnlyOverWhatSidePulseLastWrote() throws {
        world.addDevice("PulseDot")
        let dot = world.deviceID("PulseDot")
        let service = makeService()
        service.pollDevices()

        box.update { $0.setDisplay(.manual, forDevice: dot) }
        XCTAssertEqual(try clear(service, dot), false, "SidePulse never wrote to it")
        XCTAssertEqual(world.program("PulseDot"), "boot")

        box.update { $0.setDisplay(.agent, forDevice: dot) }
        service.syncNow(mode: .working)
        let working = RuntimePrograms.expected(.working, ledCount: 2)
        XCTAssertEqual(try clear(service, dot), false, "not Manual")
        XCTAssertEqual(world.program("PulseDot"), working)

        box.update { $0.setDisplay(.manual, forDevice: dot) }
        XCTAssertEqual(try clear(service, dot), true)
        XCTAssertEqual(world.program("PulseDot"), "off")

        box.update { $0.setDisplay(.agent, forDevice: dot) }
        XCTAssertEqual(service.syncNow(mode: .working)[dot]?.changed, true)
        XCTAssertEqual(world.program("PulseDot"), working)
        box.update { $0.setDisplay(.manual, forDevice: dot) }
        world.overwrite("PulseDot", with: "#FF00FF pulse")
        XCTAssertEqual(try clear(service, dot), false)
        XCTAssertEqual(world.program("PulseDot"), "#FF00FF pulse")
    }

    /// Regression: after a bounded stop() gave up, a write stuck in open() and the syncs queued behind it
    /// landed once open() returned.
    func testClosedServiceDropsQueuedAndBlockedWritesUntilReopened() {
        world.addDevice("PulseDot")
        let gate = LedWriteGate()
        let service = makeService(writer: gate.writer)
        service.pollDevices()
        service.syncNow(mode: .idleReady)
        let idle = RuntimePrograms.expected(.idleReady, ledCount: 2)

        gate.arm(.inOpen)
        service.requestSync(mode: .working)
        XCTAssertTrue(gate.waitForHeldWrite())
        service.requestSync(mode: .waitingForInput)
        service.preview(animationID: "kitt", seconds: 0)
        service.close(generation: service.currentGeneration)
        gate.release()
        XCTAssertTrue(service.waitUntilIdle())
        runtimeSpin(0.1)
        XCTAssertTrue(service.waitUntilIdle())
        XCTAssertEqual(world.program("PulseDot"), idle)

        service.reopen()
        service.requestSync(mode: .completed)
        XCTAssertTrue(service.waitUntilIdle())
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.completed, ledCount: 2))
    }

    func testWaitForWritesWaitsForAWriteThatPassedItsCheck() {
        world.addDevice("PulseDot")
        let service = makeService()
        service.pollDevices()
        let checking = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let reads = RuntimeInbox<Bool>()
        box.onRead = {
            // The pass reads the settings once, then the write checks them once the file is open.
            guard !Thread.isMainThread else { return }
            reads.append(true)
            guard reads.count == 2 else { return }
            checking.signal()
            release.wait()
        }
        service.requestSync(mode: .working)
        XCTAssertEqual(checking.wait(timeout: .now() + 3), .success)
        XCTAssertFalse(service.waitForWrites(timeout: 0.2))
        release.signal()
        XCTAssertTrue(service.waitForWrites(timeout: 3))
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.working, ledCount: 2))
    }

    func testStalledKeepaliveReadShowsAsWaiting() {
        world.addDevice("SidePulsePro")
        box.update { $0.setDisplay(.manual, forDevice: world.deviceID("SidePulsePro")) }
        let release = DispatchSemaphore(value: 0)
        let reader = KeepaliveReader(interval: 60) { _ in release.wait() }
        let service = makeService(keepalive: reader, stallNotice: 0.2)
        service.pollDevices()
        service.pokeKeepalive()
        XCTAssertTrue(runtimeWait { self.deviceInfos(service).first?.lastError == LedSyncService.waitingForPermissionMessage })
        release.signal()
        XCTAssertTrue(reader.waitForPendingReads())
        XCTAssertNil(deviceInfos(service).first?.lastError)
    }

    // MARK: Firmware

    func testFirmwareIsReadFromStatusAndShownInDeviceInfos() throws {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro")
        world.addDevice("NO NAME")
        try "serial SPD-1\napp_version 1.1.14\n".write(to: world.mounts.appendingPathComponent("PulseDot/STATUS.TXT"),
                                                     atomically: false, encoding: .utf8)
        try "release_version 1.1.0\n".write(to: world.mounts.appendingPathComponent("NO NAME/STATUS.TXT"),
                                            atomically: false, encoding: .utf8)
        let service = makeService()
        XCTAssertTrue(service.pollDevices())
        let dotID = world.deviceID("PulseDot")
        XCTAssertTrue(runtimeWait { self.deviceInfos(service).filter { $0.firmware != nil }.count == 2 })
        XCTAssertEqual(deviceInfos(service).first { $0.id == dotID }?.firmware,
                       FirmwareInfo(model: .dot, version: "1.1.14", serial: "SPD-1"))
        XCTAssertNil(deviceInfos(service).first { $0.id == self.world.deviceID("SidePulsePro") }?.firmware)
        XCTAssertTrue(service.checkDeviceStatus(), "a new version refreshes an open menu")
        XCTAssertFalse(service.checkDeviceStatus())
        XCTAssertTrue(logs.items.contains { $0 == "devices: SidePulse Dot (\(dotID)) runs firmware 1.1.14" }, "\(logs.items)")
        XCTAssertTrue(logs.items.contains {
            $0 == "devices: NO NAME (\(self.world.deviceID("NO NAME"))) is a SidePulse Pro that runs firmware 1.1.0"
        }, "\(logs.items)")
        XCTAssertTrue(runtimeWait { self.logs.items.contains { $0.hasPrefix("devices: no firmware version for SidePulse Pro") } })
    }

    func testFirmwareIsReadOncePerCardAndFailuresAreRetried() {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro")
        let uptime = Mutex<TimeInterval>(1000)
        let reads = RuntimeInbox<String>()
        let service = makeService(clock: { uptime.withLock { $0 } }, readFirmware: { root in
            reads.append(root.lastPathComponent)
            guard root.lastPathComponent == "PulseDot" else { throw FirmwareError("no STATUS.TXT") }
            return FirmwareInfo(model: .dot, version: "1.1.0", serial: "SPD-1")
        })
        service.pollDevices()
        XCTAssertTrue(runtimeWait { self.logs.items.contains { $0.contains("no firmware version") } })
        XCTAssertEqual(reads.items.sorted(), ["PulseDot", "SidePulsePro"])

        uptime.withLock { $0 += 30 }
        service.pollDevices()
        runtimeSpin(0.1)
        XCTAssertEqual(reads.count, 2, "neither a known version nor a recent failure is read again")

        uptime.withLock { $0 += LedSyncService.firmwareRetryInterval }
        service.pollDevices()
        XCTAssertTrue(runtimeWait { reads.count == 3 })
        XCTAssertEqual(reads.items.last, "SidePulsePro")
        XCTAssertEqual(logs.items.filter { $0.contains("no firmware version") }.count, 1, "a failure is logged once per card")

        world.removeDevice("PulseDot")
        world.addDevice("PulseDot")
        service.pollDevices()
        XCTAssertTrue(runtimeWait { reads.items.filter { $0 == "PulseDot" }.count == 2 }, "a new card is read again")
    }

    // MARK: Previews

    func testPreviewPlaysThenRestoresLiveStatus() {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro")
        box.update {
            $0.setBrightness(51, forDevice: world.deviceID("SidePulsePro"))
            $0.setDisplay(.manual, forDevice: world.deviceID("PulseDot"))
        }
        let service = makeService()
        service.pollDevices()
        service.syncNow(mode: .working)
        let live = RuntimePrograms.expected(.working, ledCount: 8, brightness: 51)
        XCTAssertEqual(world.program("SidePulsePro"), live)

        service.preview(animationID: "kitt", seconds: 0.5)
        let kitt = RuntimePrograms.program("kitt", ledCount: 8, brightness: 51)
        XCTAssertTrue(runtimeWait { self.world.program("SidePulsePro") == kitt })
        XCTAssertEqual(world.program("PulseDot"), "boot", "Manual devices are not previewed")
        XCTAssertTrue(service.isPreviewing)

        // Live updates during the preview are deferred, then applied on restore.
        service.requestSync(mode: .completed)
        service.waitUntilIdle()
        XCTAssertEqual(world.program("SidePulsePro"), kitt)
        // LEDS.LED is rewritten in place, so a read mid-write is empty: wait for the program itself.
        let completed = RuntimePrograms.expected(.completed, ledCount: 8, brightness: 51)
        XCTAssertTrue(runtimeWait { self.world.program("SidePulsePro") == completed },
                      "shows \(world.program("SidePulsePro") ?? "nothing")")
        XCTAssertFalse(service.isPreviewing)
    }

    func testNewerPreviewCancelsTheOlderRestore() {
        world.addDevice("PulseDot")
        let service = makeService()
        service.pollDevices()
        service.syncNow(mode: .working)
        let start = Date()
        service.preview(animationID: "kitt", seconds: 0.3)
        XCTAssertTrue(runtimeWait { self.world.program("PulseDot") == RuntimePrograms.program("kitt", ledCount: 2) })
        service.preview(animationID: "purple-idle", seconds: 1.2)
        let purple = RuntimePrograms.program("purple-idle", ledCount: 2)
        XCTAssertTrue(runtimeWait { self.world.program("PulseDot") == purple })
        // Well past the first preview's end: still showing the second one.
        runtimeSpin(max(0, 0.8 - Date().timeIntervalSince(start)))
        XCTAssertEqual(world.program("PulseDot"), purple)
        XCTAssertTrue(runtimeWait(timeout: 4) { self.world.program("PulseDot") == RuntimePrograms.expected(.working, ledCount: 2) })
    }

    func testPreviewIgnoresUnknownAnimationsAndManualDevices() {
        world.addDevice("PulseDot")
        let service = makeService()
        service.pollDevices()
        service.preview(animationID: "no-such-animation", seconds: 0.1)
        XCTAssertFalse(service.isPreviewing)
        box.update { $0.setDisplay(.manual, forDevice: world.deviceID("PulseDot")) }
        service.preview(animationID: "kitt", seconds: 0.1)
        runtimeSpin(0.3)
        service.waitUntilIdle()
        XCTAssertEqual(world.program("PulseDot"), "boot")
    }

    // MARK: Sleep

    func testOffForSleepHoldsBackEveryWriteUntilTurnedOn() {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro")
        box.update { $0.setDisplay(.manual, forDevice: world.deviceID("SidePulsePro")) }
        let service = makeService()
        service.pollDevices()
        service.syncNow(mode: .working)

        XCTAssertTrue(service.turnOffForSleep(timeout: 2))
        XCTAssertTrue(service.isOffForSleep)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.program("fade-off", ledCount: 2))
        XCTAssertEqual(world.program("SidePulsePro"), "boot", "Manual devices are left alone")

        service.requestSync(mode: .completed)
        XCTAssertEqual(service.syncNow(mode: .completed), [:])
        service.preview(animationID: "kitt", seconds: 0)
        runtimeSpin(0.1)
        XCTAssertTrue(service.waitUntilIdle())
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.program("fade-off", ledCount: 2))

        XCTAssertTrue(service.turnOnAfterSleep())
        XCTAssertFalse(service.turnOnAfterSleep())
        XCTAssertTrue(service.waitUntilIdle())
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.completed, ledCount: 2))
        XCTAssertEqual(logs.items.filter { $0.contains("for sleep") }.count, 1, "\(logs.items)")
    }

    /// Regression: a program without `brightness N` plays at 255, so a dimmed device flashed bright as it faded.
    func testOffForSleepKeepsTheDeviceBrightness() {
        world.addDevice("PulseDot")
        box.update { $0.setBrightness(15, forDevice: world.deviceID("PulseDot")) }
        let service = makeService()
        service.pollDevices()
        service.syncNow(mode: .working)

        service.turnOffForSleep(timeout: 2)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.program("fade-off", ledCount: 2, brightness: 15))
        service.turnOnAfterSleep()
        XCTAssertTrue(service.waitUntilIdle())
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.working, ledCount: 2, brightness: 15))
    }

    func testOffForSleepPlaysTheChosenAnimationPerLedCount() {
        world.addDevice("PulseDot")
        world.addDevice("SidePulsePro")
        box.update { $0.sleepAnimationID = "lid-closed" }
        let service = makeService()
        service.pollDevices()
        service.syncNow(mode: .working)

        service.turnOffForSleep(timeout: 2)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.program("lid-closed", ledCount: 2))
        XCTAssertEqual(world.program("SidePulsePro"), RuntimePrograms.program("lid-closed", ledCount: 8))
    }

    func testSleepEndsAPreviewWithoutItsRestore() {
        world.addDevice("PulseDot")
        let service = makeService()
        service.pollDevices()
        service.syncNow(mode: .working)
        service.preview(animationID: "kitt", seconds: 0.2)
        XCTAssertTrue(runtimeWait { self.world.program("PulseDot") == RuntimePrograms.program("kitt", ledCount: 2) })

        service.turnOffForSleep(timeout: 2)
        XCTAssertFalse(service.isPreviewing)
        runtimeSpin(0.4)
        XCTAssertTrue(service.waitUntilIdle())
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.program("fade-off", ledCount: 2))

        service.turnOnAfterSleep()
        XCTAssertTrue(service.waitUntilIdle())
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.working, ledCount: 2))
    }

    /// A status write stuck in open() when the Mac sleeps must not light the LEDs once it returns.
    func testStatusWriteBlockedAtSleepIsSkipped() {
        world.addDevice("PulseDot")
        let gate = LedWriteGate()
        let service = makeService(writer: gate.writer)
        service.pollDevices()
        gate.arm(.inOpen)
        service.requestSync(mode: .working)
        XCTAssertTrue(gate.waitForHeldWrite())

        XCTAssertFalse(service.turnOffForSleep(timeout: 0.1), "the sleep write waits behind the stuck one")
        gate.release()
        XCTAssertTrue(service.waitUntilIdle())
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.program("fade-off", ledCount: 2))
    }

    /// A sleep write that only gets its turn after the wake must not turn the LEDs off.
    func testLateSleepWriteAfterWakeIsSkipped() {
        world.addDevice("PulseDot")
        let gate = LedWriteGate()
        let service = makeService(writer: gate.writer)
        service.pollDevices()
        service.syncNow(mode: .idleReady)
        gate.arm(.inOpen)
        service.requestSync(mode: .working)
        XCTAssertTrue(gate.waitForHeldWrite())

        XCTAssertFalse(service.turnOffForSleep(timeout: 0.1))
        XCTAssertTrue(service.turnOnAfterSleep())
        gate.release()
        XCTAssertTrue(service.waitUntilIdle())
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.working, ledCount: 2))
    }

    func testDryRunNeverWritesForSleep() {
        world.addDevice("PulseDot")
        let service = makeService(dryRun: true)
        service.pollDevices()
        service.syncNow(mode: .working)
        XCTAssertTrue(service.turnOffForSleep(timeout: 2))
        XCTAssertEqual(world.program("PulseDot"), "boot")
        XCTAssertTrue(logs.items.contains { $0.contains("would turn off") }, "\(logs.items)")
    }

    func testReopenEndsSleep() {
        world.addDevice("PulseDot")
        let service = makeService()
        service.pollDevices()
        service.turnOffForSleep(timeout: 2)
        service.close(generation: service.currentGeneration)
        service.reopen()
        XCTAssertFalse(service.isOffForSleep)
        service.syncNow(mode: .working)
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.working, ledCount: 2))
    }

    func testFinishPreviewNowRestoresImmediately() {
        world.addDevice("PulseDot")
        let service = makeService()
        service.pollDevices()
        service.syncNow(mode: .idleReady)
        service.preview(animationID: "kitt", seconds: 30)
        XCTAssertTrue(runtimeWait { self.world.program("PulseDot") == RuntimePrograms.program("kitt", ledCount: 2) })
        service.finishPreviewNow()
        service.waitUntilIdle()
        XCTAssertEqual(world.program("PulseDot"), RuntimePrograms.expected(.idleReady, ledCount: 2))
        XCTAssertFalse(service.isPreviewing)
    }

}
