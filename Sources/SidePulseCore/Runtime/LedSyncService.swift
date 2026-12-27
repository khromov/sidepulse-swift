import Darwin
import Foundation
import Synchronization

/// Device I/O runs on the serial `ioQueue` while what the UI reads sits in the `shared` mutex,
/// so readers never wait for a slow SD write (see docs/ARCHITECTURE.md, Runtime threading).
public final class LedSyncService: @unchecked Sendable {
    /// Shown for any stall past `stallNotice`, since that is almost always open()
    /// blocked on the macOS removable-volume prompt.
    static let waitingForPermissionMessage = "Waiting for macOS permission to access this device — check for a system prompt"
    static let accessDeniedMessage = "macOS denied access. Allow SidePulse in System Settings › Privacy & Security "
        + "› Files and Folders (Removable Volumes)"

    /// Program, target, the text the file must still hold (if any), and the check made once open() returns.
    typealias FileWriter = @Sendable (String, URL, String?, () -> Bool) throws -> Bool
    static let fileWriter: FileWriter = { try LedWriter.write($0, to: $1, ifHolding: $2, shouldWrite: $3) }

    public let dryRun: Bool

    private let settingsProvider: @Sendable () -> SidePulseSettings
    private let roots: [URL]?
    private let log: @Sendable (String) -> Void
    private let keepalive: KeepaliveReader
    private let clock: @Sendable () -> TimeInterval
    /// Wall-clock time, for Dark Hours.
    private let now: @Sendable () -> Date
    private let discover: @Sendable ([URL]?) -> [DeviceCandidate]
    private let writeFile: FileWriter
    private let channel: LedChannel
    /// Keeps each Pro's saved storage mode in step with the setting; off for one-shot commands.
    private let managesStorage: Bool
    private let readFirmware: @Sendable (URL) throws -> FirmwareInfo
    /// Seconds after which a running write or keepalive read counts as stuck.
    let stallNotice: TimeInterval
    /// A failed firmware read (no STATUS.TXT, or no permission yet) is tried again this often.
    static let firmwareRetryInterval: TimeInterval = 60
    static let storageRetryInterval: TimeInterval = 60
    /// After a firmware image, the version is read again this often for up to `rereadWindow`.
    static let rereadInterval: TimeInterval = 10
    static let rereadWindow: TimeInterval = 60

    let ioQueue = DispatchQueue(label: "sidepulse.leds.io", qos: .utility)
    /// Concurrent, so a card that hangs its read never delays another device's.
    private let firmwareQueue = DispatchQueue(label: "sidepulse.leds.firmware", qos: .utility, attributes: .concurrent)

    private let shared = Mutex(Shared())

    private struct Shared {
        var devices: [DeviceCandidate] = []
        var signatures: [String: String] = [:]
        /// Hot-plugged volumes, whose new card plays INIT.LED while LEDS.LED may still match.
        var resetIDs: Set<String> = []
        var latestMode: AgentMode?
        var syncScheduled = false
        var previewToken = 0
        /// Cleared by the preview's restore rather than by comparing it with the clock.
        var previewUntil: TimeInterval?
        var errors: [String: String] = [:]
        /// Kept apart from `errors`, which every sync clears for a non-Agent device.
        var clearErrors: [String: String] = [:]
        var writesStarted: [String: TimeInterval] = [:]
        /// Per device, so waiting on one device's write never waits on another's.
        var writeGroups: [String: DispatchGroup] = [:]
        var reportedErrors: [String: String] = [:]
        var syncPasses = 0
        var keepaliveError: String?
        var firmware: [String: FirmwareRead] = [:]
        var firmwareChanged = false
        var storage: [String: StorageStatus] = [:]
        /// Work runs only while open and in the generation it was queued in.
        var outputOpen = true
        var generation = 0
        /// Set while the LEDs are off for sleep, and new for each sleep so a late write of an old one is skipped.
        var sleepToken: Int?
        var sleeps = 0
        /// Devices taking a firmware image, by the time their LED writes may resume.
        var holds: [String: TimeInterval] = [:]
        /// Devices whose firmware may have changed without a remount, by when to stop looking.
        var rereadUntil: [String: TimeInterval] = [:]
    }

    /// Read once per mounted card, which `signature` tells apart.
    private struct FirmwareRead {
        var signature: String
        var info: FirmwareInfo?
        var startedAt: TimeInterval
        var running: Bool
        var failures = 0
    }

    // I/O-queue-only state.
    private var controllers: [String: AgentLedController] = [:]
    private var lastDisplay: [String: LedDisplay] = [:]
    private var lastWritten: [String: LastProgram] = [:]
    private var storageChecks: [String: StorageCheck] = [:]
    private var wasDark = false
    static let darkAnimationID = "immediate-off"

    private struct LastProgram {
        var program: String
        /// Set for a program sent through the channel, which macOS does not see in `LEDS.LED`.
        var receipt: Receipt?
    }

    private struct Receipt {
        var transferID: UInt32
        /// `LEDS.LED` as it was, because a program that something else writes there takes over the LEDs.
        var file: FileStamp?
    }

    private struct FileStamp: Equatable {
        var size: off_t
        var seconds: Int
        var nanoseconds: Int
        /// FAT keeps times to 2 seconds only, so a quick write of the same size shows just here.
        var program: String?

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            size = info.st_size; seconds = info.st_mtimespec.tv_sec; nanoseconds = info.st_mtimespec.tv_nsec
            program = LedWriter.read(url)
        }
    }

    private struct StorageCheck {
        var wanted: StorageMode
        var firmware: String
        var at: TimeInterval
        var settled: Bool
    }

    public convenience init(settings: @escaping @Sendable () -> SidePulseSettings,
                            roots: [URL]? = nil,
                            dryRun: Bool = false,
                            log: @escaping @Sendable (String) -> Void = { _ in },
                            channel: LedChannel = .live) {
        self.init(settings: settings, roots: roots, dryRun: dryRun, log: log, keepalive: KeepaliveReader(), channel: channel)
    }

    init(settings: @escaping @Sendable () -> SidePulseSettings,
         roots: [URL]?,
         dryRun: Bool,
         log: @escaping @Sendable (String) -> Void,
         keepalive: KeepaliveReader,
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         now: @escaping @Sendable () -> Date = { Date() },
         discover: @escaping @Sendable ([URL]?) -> [DeviceCandidate] = { DeviceDiscovery.discover(roots: $0) },
         writeFile: @escaping FileWriter = LedSyncService.fileWriter,
         channel: LedChannel = .live,
         managesStorage: Bool = false,
         readFirmware: @escaping @Sendable (URL) throws -> FirmwareInfo = { try FirmwareInfo.read(volume: $0) },
         stallNotice: TimeInterval = 2) {
        self.settingsProvider = settings
        self.roots = roots
        self.dryRun = dryRun
        self.log = log
        self.keepalive = keepalive
        self.clock = clock
        self.now = now
        self.discover = discover
        self.writeFile = writeFile
        self.channel = channel
        self.managesStorage = managesStorage
        self.readFirmware = readFirmware
        self.stallNotice = stallNotice
    }

    // MARK: Devices

    /// Runs discovery on the calling thread, which a hung mount can block.
    @discardableResult
    public func pollDevices() -> Bool {
        let found = discover(roots)
        var signatures: [String: String] = [:]
        for device in found { signatures[device.id] = Self.signature(of: device) }

        let (added, removed, changed) = shared.withLock { state -> ([DeviceCandidate], [String], Bool) in
            let previous = state.signatures
            state.devices = found
            guard previous != signatures else { return ([], [], false) }
            for (id, signature) in previous where signatures[id] != signature {
                state.resetIDs.insert(id)
            }
            let removed = previous.keys.filter { signatures[$0] == nil }.sorted()
            for id in removed {
                state.errors[id] = nil
                state.clearErrors[id] = nil
            }
            state.storage = state.storage.filter { previous[$0.key] == signatures[$0.key] }
            state.signatures = signatures
            return (found.filter { previous[$0.id] == nil }, removed, true)
        }
        if !added.isEmpty {
            log("devices: connected " + added.map { "\($0.displayName) (\($0.root.path))" }.joined(separator: ", "))
        }
        if !removed.isEmpty {
            log("devices: disconnected " + removed.joined(separator: ", "))
        }
        readFirmwareIfDue(found, signatures: signatures)
        return changed
    }

    private func readFirmwareIfDue(_ devices: [DeviceCandidate], signatures: [String: String]) {
        guard !dryRun else { return }
        let now = clock()
        let due = shared.withLock { state -> [(DeviceCandidate, String)] in
            state.firmware = state.firmware.filter { signatures[$0.key] != nil }
            var due: [(DeviceCandidate, String)] = []
            for device in devices {
                guard let signature = signatures[device.id] else { continue }
                let previous = state.firmware[device.id]
                var read = FirmwareRead(signature: signature, info: nil, startedAt: now, running: true)
                if let previous, previous.signature == signature {
                    let age = now - previous.startedAt
                    let held = state.holds[device.id].map { now < $0 } ?? false
                    let upgraded = !held && age >= Self.rereadInterval && state.rereadUntil[device.id].map { now < $0 } ?? false
                    guard !previous.running,
                          upgraded || previous.info == nil && age >= Self.firmwareRetryInterval else { continue }
                    read.info = previous.info
                    read.failures = previous.failures
                } else if previous?.info != nil {
                    state.firmwareChanged = true
                }
                state.firmware[device.id] = read
                due.append((device, signature))
            }
            return due
        }
        for (device, signature) in due {
            firmwareQueue.async { [self] in
                var info: FirmwareInfo?
                var failure: String?
                var logVersion = false
                do { info = try readFirmware(device.root) } catch { failure = ErrorText.describe(error) }
                let firstFailure = shared.withLock { state -> Bool in
                    guard var read = state.firmware[device.id], read.signature == signature else { return false }
                    let changed = info != nil && info != read.info
                    if changed { state.rereadUntil[device.id] = nil }
                    read.running = false
                    read.info = info
                    if info == nil { read.failures += 1 }
                    state.firmware[device.id] = read
                    if changed { state.firmwareChanged = true }
                    logVersion = changed
                    return read.failures == 1 && info == nil
                }
                if let info, logVersion {
                    let model = info.model.productName == device.displayName ? "" : "is a \(info.model.productName) that "
                    log("devices: \(device.displayName) (\(device.root.path)) \(model)runs firmware \(info.version)")
                    if let warning = FirmwarePresentation.readOnlyWarning(info, wantsReadOnly: settingsProvider().proReadOnly) {
                        log("devices: \(device.displayName) (\(device.root.path)): \(warning)")
                    }
                    // The storage mode waits for the version, which can arrive after the first sync.
                    if managesStorage, let mode = shared.withLock({ $0.latestMode }) { requestSync(mode: mode) }
                } else if firstFailure, let failure {
                    log("devices: no firmware version for \(device.displayName) (\(device.root.path)): \(failure)")
                }
            }
        }
    }

    public var connectedDevices: [DeviceCandidate] {
        shared.withLock { $0.devices }
    }

    /// Takes `settings` so the runtime can pass the UI's settings, including changes
    /// still being saved.
    public func deviceInfos(settings: SidePulseSettings) -> [DeviceInfo] {
        let (devices, errors) = shownErrors()
        let (firmware, storage) = shared.withLock { ($0.firmware.compactMapValues(\.info), $0.storage) }
        var infos: [DeviceInfo] = []
        var seen = Set<String>()
        for device in devices where seen.insert(device.id).inserted {
            infos.append(DeviceInfo(id: device.id, name: device.displayName, root: device.root, target: device.target,
                                    connected: true, display: settings.display(forDevice: device.id),
                                    brightness: settings.brightness(forDevice: device.id),
                                    ledCount: device.ledCount, lastError: errors[device.id],
                                    firmware: firmware[device.id], storage: storage[device.id]))
        }
        for entry in settings.devices where seen.insert(entry.id).inserted {
            let root = URL(fileURLWithPath: DeviceDiscovery.expandTilde(entry.path), isDirectory: true)
            let target = DeviceDiscovery.target(forDevicePath: root)
            infos.append(DeviceInfo(id: entry.id, name: entry.name, root: root, target: target, connected: false,
                                    display: entry.display, brightness: LedProgram.clampBrightness(entry.brightness),
                                    ledCount: DeviceDiscovery.ledCount(forTarget: target)))
        }
        infos.sort { a, b in
            if a.connected != b.connected { return a.connected }
            let nameA = DeviceDiscovery.normalizedName(a.name)
            let nameB = DeviceDiscovery.normalizedName(b.name)
            if nameA != nameB { return nameA < nameB }
            return a.root.path < b.root.path
        }
        return Self.disambiguated(infos)
    }

    private func shownErrors() -> (devices: [DeviceCandidate], errors: [String: String]) {
        let stalledReads = keepalive.stalledFiles(after: stallNotice)
        let now = clock()
        return shared.withLock { state in
            var errors = state.clearErrors.merging(state.errors) { $1 }
            for device in state.devices {
                let writeStalled = state.writesStarted[device.id].map { now - $0 > stallNotice } ?? false
                if writeStalled || stalledReads.contains(KeepaliveReader.statusFile(for: device.target).path) {
                    errors[device.id] = Self.waitingForPermissionMessage
                }
            }
            return (state.devices, errors)
        }
    }

    /// Returns true when a shown error or firmware version changed since the last call, so an open
    /// menu can refresh.
    func checkDeviceStatus() -> Bool {
        let (devices, errors) = shownErrors()
        let (previous, firmwareChanged) = shared.withLock { state -> ([String: String], Bool) in
            defer {
                state.reportedErrors = errors
                state.firmwareChanged = false
            }
            return (state.reportedErrors, state.firmwareChanged)
        }
        for device in devices where errors[device.id] == Self.waitingForPermissionMessage
            && previous[device.id] != Self.waitingForPermissionMessage {
            log("leds: \(device.displayName) (\(device.root.path)) has not answered for over "
                + "\(Int(stallNotice.rounded())) s; waiting for macOS permission?")
        }
        return errors != previous || firmwareChanged
    }

    /// Expects `infos` in display order, because the first of each duplicate keeps the
    /// plain name.
    static func disambiguated(_ infos: [DeviceInfo]) -> [DeviceInfo] {
        var counts: [String: Int] = [:]
        for info in infos { counts[info.name, default: 0] += 1 }
        guard counts.values.contains(where: { $0 > 1 }) else { return infos }

        var used = Set(infos.map(\.name).filter { counts[$0] == 1 })
        return infos.map { info in
            guard counts[info.name, default: 0] > 1 else { return info }
            if used.insert(info.name).inserted { return info }
            var copy = info
            let rootName = info.root.lastPathComponent
            var candidate = "\(info.name) (\(rootName.isEmpty ? info.root.path : rootName))"
            if used.contains(candidate) { candidate = "\(info.name) (\(info.root.path))" }
            let base = candidate
            var number = 2
            while used.contains(candidate) {
                candidate = "\(base) \(number)"
                number += 1
            }
            used.insert(candidate)
            copy.name = candidate
            return copy
        }
    }

    /// Includes the volume root's dev:ino so a different card mounted under the same
    /// name counts as changed and gets its program rewritten.
    static func signature(of device: DeviceCandidate) -> String {
        var info = stat()
        let identity = stat(device.root.path, &info) == 0 ? "\(info.st_dev):\(info.st_ino)" : "missing"
        return "\(device.target.path)|\(identity)"
    }

    // MARK: Firmware updates

    /// Keeps LED writes and keepalive reads off a device while it takes a firmware image. Returns false if a write
    /// already under way did not finish in time.
    public func hold(deviceID: String) -> Bool {
        shared.withLock { $0.holds[deviceID] = .infinity }
        return waitForWrites(deviceID: deviceID, timeout: 5)
    }

    /// `delay` leaves the device time to apply the image and restart.
    public func releaseHold(deviceID: String, after delay: TimeInterval) {
        let end = clock() + delay
        shared.withLock { state in
            state.holds[deviceID] = end
            // The volume can stay mounted, or come back unchanged between two polls.
            state.rereadUntil[deviceID] = end + Self.rereadWindow
        }
    }

    private func isHeld(_ id: String) -> Bool {
        let now = clock()
        return shared.withLock { state in
            guard let until = state.holds[id] else { return false }
            if now < until { return true }
            state.holds[id] = nil
            return false
        }
    }

    // MARK: Syncing

    /// Coalesced without ever dropping the latest mode, which the Python version could.
    public func requestSync(mode: AgentMode) {
        let (schedule, generation) = shared.withLock { state -> (Bool, Int) in
            state.latestMode = mode
            guard !state.syncScheduled else { return (false, state.generation) }
            state.syncScheduled = true
            return (true, state.generation)
        }
        if schedule {
            ioQueue.async { [self] in runScheduledSync(generation: generation) }
        }
    }

    /// Unlike `requestSync`, runs even while a preview plays.
    @discardableResult
    public func syncNow(mode: AgentMode) -> [String: LedSyncResult] {
        let generation = currentGeneration
        return ioQueue.sync {
            shared.withLock { $0.latestMode = mode }
            return performSync(mode: mode, generation: generation)
        }
    }

    /// Normal syncs wait for the preview's restore, and a newer preview cancels the
    /// older restore.
    public func preview(animationID: String, seconds: TimeInterval = 3) {
        guard AnimationLibrary.animation(id: animationID) != nil else {
            log("leds: preview skipped, unknown animation \(animationID)")
            return
        }
        guard !settingsProvider().darkHours.isActive(at: now()) else {
            log("leds: preview skipped during Dark Hours")
            return
        }
        let duration = seconds.isFinite ? min(max(0, seconds), 600) : 3
        let (token, generation) = shared.withLock { state -> (Int, Int) in
            state.previewToken += 1
            state.previewUntil = clock() + duration
            return (state.previewToken, state.generation)
        }
        ioQueue.async { [self] in
            guard shared.withLock({ $0.previewToken }) == token else { return }
            writePreview(animationID, generation: generation)
        }
        ioQueue.asyncAfter(deadline: .now() + duration) { [self] in
            restoreAfterPreview(token: token, generation: generation)
        }
    }

    /// Writes `off` only while the device is still Manual and its `LEDS.LED` still holds what SidePulse
    /// last wrote there, so a program written meanwhile survives; `completion` runs on the I/O queue.
    func clearManualDevice(deviceID: String, completion: @escaping @Sendable (Result<Bool, Error>) -> Void) {
        let generation = currentGeneration
        ioQueue.async { [self] in
            completion(Result { try clearOnQueue(deviceID: deviceID, generation: generation) })
        }
    }

    /// Fades Agent Status devices to off and holds back every other write until `turnOnAfterSleep()`.
    /// Waits up to `timeout` for the writes, because the Mac sleeps once this returns.
    @discardableResult
    public func turnOffForSleep(timeout: TimeInterval) -> Bool {
        let (token, generation) = shared.withLock { state -> (Int, Int) in
            state.sleeps += 1
            state.sleepToken = state.sleeps
            // Ends a preview without its restore, which would light the LEDs again.
            state.previewToken += 1
            state.previewUntil = nil
            return (state.sleeps, state.generation)
        }
        let done = DispatchSemaphore(value: 0)
        ioQueue.async { [self] in
            writeSleepProgram(token: token, generation: generation)
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// Returns whether the LEDs were off for sleep.
    @discardableResult
    public func turnOnAfterSleep() -> Bool {
        let (wasOff, mode) = shared.withLock { state -> (Bool, AgentMode?) in
            defer { state.sleepToken = nil }
            return (state.sleepToken != nil, state.latestMode)
        }
        if wasOff, let mode { requestSync(mode: mode) }
        return wasOff
    }

    public var isOffForSleep: Bool { shared.withLock { $0.sleepToken != nil } }

    public func pokeKeepalive(now: Date = Date()) {
        pokeKeepalive(devices: connectedDevices, now: now, generation: currentGeneration)
    }

    @discardableResult
    public func waitUntilIdle(timeout: TimeInterval = 5) -> Bool {
        let done = DispatchSemaphore(value: 0)
        ioQueue.async { done.signal() }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// Skips writes still blocked in open(), which re-check the settings once it returns.
    func waitForWrites(deviceID: String? = nil, timeout: TimeInterval) -> Bool {
        let deadline = DispatchTime.now() + timeout
        let groups = shared.withLock { state -> [DispatchGroup] in
            guard let deviceID else { return Array(state.writeGroups.values) }
            return state.writeGroups[deviceID].map { [$0] } ?? []
        }
        return groups.allSatisfy { $0.wait(timeout: deadline) == .success }
    }

    @discardableResult
    func waitForKeepaliveReads(timeout: TimeInterval) -> Bool {
        keepalive.waitForPendingReads(timeout: timeout)
    }

    func finishPreviewNow() {
        let generation = currentGeneration
        ioQueue.async { [self] in
            let (active, mode) = shared.withLock { state -> (Bool, AgentMode?) in
                let active = state.previewUntil != nil
                state.previewToken += 1
                state.previewUntil = nil
                return (active, state.latestMode)
            }
            if active, let mode { _ = performSync(mode: mode, generation: generation) }
        }
    }

    var currentGeneration: Int { shared.withLock { $0.generation } }

    /// Work queued in `generation`, including a write still blocked in open(), never lands
    /// afterwards.
    func close(generation: Int) {
        shared.withLock { state in
            if state.generation == generation { state.outputOpen = false }
        }
    }

    /// A sync still queued from the old generation will skip, so a new one may be scheduled.
    func reopen() {
        shared.withLock { state in
            state.generation += 1
            state.outputOpen = true
            state.syncScheduled = false
            state.sleepToken = nil
        }
    }

    var syncPassCount: Int { shared.withLock { $0.syncPasses } }

    var isPreviewing: Bool { shared.withLock { $0.previewUntil != nil } }

    // MARK: I/O queue

    private func isCurrent(_ generation: Int) -> Bool {
        shared.withLock { $0.outputOpen && $0.generation == generation }
    }

    private func runScheduledSync(generation: Int) {
        let (mode, previewing) = shared.withLock { state -> (AgentMode?, Bool) in
            state.syncScheduled = false
            return (state.latestMode, state.previewUntil != nil)
        }
        // A playing preview restores the latest mode itself when it ends.
        guard let mode, !previewing else { return }
        _ = performSync(mode: mode, generation: generation)
    }

    private func performSync(mode: AgentMode, generation: Int) -> [String: LedSyncResult] {
        guard isCurrent(generation), !isOffForSleep else { return [:] }
        // Resets are applied here, right before the sync, so a reset never races a write.
        let (devices, resetIDs) = shared.withLock { state -> ([DeviceCandidate], Set<String>) in
            defer {
                state.resetIDs = []
                state.syncPasses += 1
            }
            return (state.devices, state.resetIDs)
        }
        for id in resetIDs {
            controllers[id] = nil
            storageChecks[id] = nil
        }
        // Forget devices that are gone (their controllers were reset by the poll).
        let ids = Set(devices.map(\.id))
        lastDisplay = lastDisplay.filter { ids.contains($0.key) }
        lastWritten = lastWritten.filter { ids.contains($0.key) }
        storageChecks = storageChecks.filter { ids.contains($0.key) }

        let settings = settingsProvider()
        let dark = settings.darkHours.isDark(for: mode, at: now())
        if dark != wasDark {
            log("leds: Dark Hours \(dark ? "turned the LEDs off" : "let the LEDs back on")")
            wasDark = dark
        }
        let animationID = dark ? Self.darkAnimationID : settings.animationID(for: mode)
        var results: [String: LedSyncResult] = [:]
        for device in devices {
            // Before the LED write, because the device remembers only its latest transfer.
            if managesStorage { applyStorageMode(settings.proReadOnly ? .readonly : .on, to: device, generation: generation) }
            let display = settings.display(forDevice: device.id)
            if lastDisplay[device.id] != display {
                controllers[device.id] = nil
                lastDisplay[device.id] = display
            }
            guard display == .agent else {
                record(error: nil, for: device)
                continue
            }
            guard !isHeld(device.id) else { continue }
            shared.withLock { $0.clearErrors[device.id] = nil }
            let controller = controller(for: device)
            controller.isCurrent = { [unowned self] in isShowing($0, on: device) }
            controller.brightness = settings.brightness(forDevice: device.id)
            let result = controller.sync(mode: mode, animationID: animationID) { [self] program in
                try write(program, to: device, display: .agent, generation: generation, when: { !isOffForSleep })
            }
            results[device.id] = result
            if result.changed {
                let readOnly = lastWritten[device.id]?.receipt != nil
                log("leds: \(dryRun ? "would write" : readOnly ? "sent" : "wrote") \(mode.displayState.label) (\(animationID)) "
                    + "to \(device.displayName) at \(readOnly ? device.root.path : device.target.path)")
            }
            record(error: result.error, for: device)
        }
        pokeKeepalive(devices: devices, now: Date(), generation: generation)
        return results
    }

    private func controller(for device: DeviceCandidate) -> AgentLedController {
        if let existing = controllers[device.id], existing.target == device.target { return existing }
        let controller = AgentLedController(target: device.target, dryRun: dryRun)
        controllers[device.id] = controller
        return controller
    }

    private func record(error: String?, for device: DeviceCandidate) {
        let previous = shared.withLock { state -> String? in
            let previous = state.errors[device.id]
            state.errors[device.id] = error
            return previous
        }
        guard error != previous else { return }
        if let error {
            log("leds: error \(device.displayName) (\(device.root.path)): \(error)")
        } else if previous != nil {
            log("leds: \(device.displayName) (\(device.root.path)) recovered")
        }
    }

    private func writePreview(_ animationID: String, generation: Int) {
        guard isCurrent(generation) else { return }
        let settings = settingsProvider()
        for device in connectedDevices where settings.display(forDevice: device.id) == .agent {
            do {
                let program = try LedProgram.program(animationID: animationID, ledCount: device.ledCount,
                                                     brightness: settings.brightness(forDevice: device.id))
                if dryRun {
                    try LedText.validate(program)
                } else if try !write(program, to: device, display: .agent, generation: generation,
                                     when: { !isOffForSleep }) {
                    continue
                }
                log("leds: preview \(animationID) on \(device.displayName) at \(device.target.path)")
            } catch {
                log("leds: preview error \(device.displayName): \(error.localizedDescription)")
            }
        }
    }

    private func restoreAfterPreview(token: Int, generation: Int) {
        let (current, mode) = shared.withLock { state -> (Bool, AgentMode?) in
            guard state.previewToken == token else { return (false, nil) }
            state.previewUntil = nil
            return (true, state.latestMode)
        }
        guard current, let mode else { return }
        _ = performSync(mode: mode, generation: generation)
    }

    private func clearOnQueue(deviceID: String, generation: Int) throws -> Bool {
        guard isCurrent(generation) else { return false }
        guard let device = connectedDevices.first(where: { $0.id == deviceID }) else {
            throw LedError.writeFailed("\(deviceID) is not connected.")
        }
        controllers[deviceID] = nil
        guard !dryRun, let expected = lastWritten[deviceID]?.program else { return false }
        do {
            let written = try write("off", to: device, display: .manual, generation: generation, ifHolding: expected,
                                    when: { true })
            shared.withLock { $0.clearErrors[deviceID] = nil }
            return written
        } catch {
            shared.withLock { $0.clearErrors[deviceID] = error.localizedDescription }
            throw error
        }
    }

    private func writeSleepProgram(token: Int, generation: Int) {
        guard isCurrent(generation) else { return }
        let settings = settingsProvider()
        for device in connectedDevices where settings.display(forDevice: device.id) == .agent {
            guard !dryRun else {
                log("leds: would turn off \(device.displayName) at \(device.target.path) for sleep")
                continue
            }
            do {
                // Without the device's brightness the fade would start at full brightness.
                let program = try LedProgram.program(animationID: settings.sleepAnimationID, ledCount: device.ledCount,
                                                     brightness: settings.brightness(forDevice: device.id))
                if try write(program, to: device, display: .agent, generation: generation,
                             when: { shared.withLock { $0.sleepToken == token } }) {
                    log("leds: turned off \(device.displayName) at \(device.target.path) for sleep")
                }
            } catch {
                log("leds: could not turn off \(device.displayName) for sleep: \(error.localizedDescription)")
            }
        }
    }

    /// Returns false without writing if, once open() returns, the device is no longer in `display` mode,
    /// `wanted` fails or this work's generation is over (open() can wait on a permission prompt).
    private func write(_ program: String, to device: DeviceCandidate, display: LedDisplay, generation: Int,
                       ifHolding expected: String? = nil, when wanted: () -> Bool) throws -> Bool {
        let group = writeGroup(for: device.id)
        shared.withLock { $0.writesStarted[device.id] = clock() }
        var entered = false
        defer {
            if entered { group.leave() }
            shared.withLock { $0.writesStarted[device.id] = nil }
        }
        do {
            let check = { [self] in
                // Entered before the check: a settings change made before
                // `waitForWrites` is either seen here or waited for there.
                group.enter()
                entered = true
                return isCurrent(generation) && !isHeld(device.id)
                    && settingsProvider().display(forDevice: device.id) == display && wanted()
            }
            switch try transport(for: device) {
            case .file:
                guard try writeFile(program, device.target, expected, check) else { return false }
                lastWritten[device.id] = LastProgram(program: program)
            case .channel:
                let file = FileStamp(device.target)
                var replacing: UInt32?
                if let expected {
                    guard let last = lastWritten[device.id], last.program == expected, let receipt = last.receipt,
                          receipt.file == file else { return false }
                    replacing = receipt.transferID
                }
                guard let id = try channel.send(program, device.root, replacing, check) else { return false }
                lastWritten[device.id] = LastProgram(program: program, receipt: Receipt(transferID: id, file: file))
            }
            return true
        } catch LedError.accessDenied(let detail) {
            let shown = shared.withLock { $0.errors[device.id] ?? $0.clearErrors[device.id] }
            if shown != Self.accessDeniedMessage { log("leds: \(device.displayName) (\(device.root.path)): \(detail)") }
            throw LedError.writeFailed(Self.accessDeniedMessage)
        }
    }

    private func knownFirmware(_ device: DeviceCandidate) -> FirmwareInfo? {
        shared.withLock { state in
            state.firmware[device.id].flatMap { $0.signature == state.signatures[device.id] ? $0.info : nil }
        }
    }

    private func transport(for device: DeviceCandidate) throws -> LedTransport {
        let firmware = try knownFirmware(device) ?? LedTransport.firmware(for: device.target, read: readFirmware)
        return LedTransport.preferred(for: device.target, firmware: firmware)
    }

    /// Also notices that the card lost power, for example while the Mac slept, because it forgets its last transfer.
    private func isShowing(_ program: String, on device: DeviceCandidate) -> Bool {
        guard let last = lastWritten[device.id], let receipt = last.receipt else { return LedWriter.read(device.target) == program }
        guard last.program == program, FileStamp(device.target) == receipt.file else { return false }
        do {
            return try channel.showing(device.root) == receipt.transferID
        } catch is ReadChannel.Busy {
            // Sending again would only wait for the same lock.
            return true
        } catch {
            return false
        }
    }

    private func applyStorageMode(_ wanted: StorageMode, to device: DeviceCandidate, generation: Int) {
        guard !dryRun, let firmware = knownFirmware(device),
              LedTransport.preferred(for: device.target, firmware: firmware) == .channel else { return }
        let now = clock()
        if let last = storageChecks[device.id], last.wanted == wanted, last.firmware == firmware.version,
           last.settled || now - last.at < Self.storageRetryInterval { return }
        let group = writeGroup(for: device.id)
        group.enter()
        shared.withLock { $0.writesStarted[device.id] = now }
        defer {
            shared.withLock { $0.writesStarted[device.id] = nil }
            group.leave()
        }
        // Checked after entering, so that `hold` either is seen here or waits for this.
        guard isCurrent(generation), !isHeld(device.id) else { return }
        storageChecks[device.id] = StorageCheck(wanted: wanted, firmware: firmware.version, at: now, settled: false)
        do {
            var status = try channel.storage(device.root, nil)
            if let current = status, current.saved != wanted {
                status = try channel.storage(device.root, wanted)
                guard status?.saved == wanted else { throw LedError.writeFailed("the device kept its old setting") }
                log("devices: \(device.displayName) (\(device.root.path)) will mount "
                    + "\(wanted == .readonly ? "read-only" : "writable") once reinserted")
            }
            storageChecks[device.id]?.settled = true
            shared.withLock { state in
                guard state.storage[device.id] != status else { return }
                state.storage[device.id] = status
                state.firmwareChanged = true
            }
        } catch {
            log("devices: could not switch \(device.displayName) (\(device.root.path)) to "
                + "\(wanted.rawValue) storage: \(ErrorText.describe(error))")
        }
    }

    private func writeGroup(for id: String) -> DispatchGroup {
        shared.withLock { state in
            if let group = state.writeGroups[id] { return group }
            let group = DispatchGroup()
            state.writeGroups[id] = group
            return group
        }
    }

    private func pokeKeepalive(devices: [DeviceCandidate], now: Date, generation: Int) {
        // Only the MacBook SD reader powers down an idle card: Dots (USB) are skipped.
        let targets = devices.filter { $0.ledCount == 8 && !isHeld($0.id) }.map(\.target)
        guard !dryRun, !targets.isEmpty, isCurrent(generation) else { return }
        keepalive.poke(targets: targets, now: now)
        let error = keepalive.lastError
        let previous = shared.withLock { state -> String? in
            let previous = state.keepaliveError
            state.keepaliveError = error
            return previous
        }
        if let error, error != previous { log("leds: keepalive error: \(error)") }
    }
}
