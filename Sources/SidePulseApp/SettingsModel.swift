import Foundation
import SidePulseCore

/// Applies each change locally before handing it to the runtime so controls do not snap back while it catches up.
@MainActor
final class SettingsModel: ObservableObject {
    @Published private(set) var settings: SidePulseSettings
    @Published private(set) var devices: [DeviceInfo] = []
    @Published private(set) var firmwareUpdates: [String: FirmwareUpdateState] = [:]
    @Published private(set) var hooks: [HookState] = []
    @Published private(set) var launchAtLogin = false
    @Published private(set) var keepAwakeActive = false
    @Published private(set) var busyProviders: Set<HookProvider> = []
    @Published private(set) var hookNotes: [HookProvider: [String]] = [:]
    @Published private(set) var cliLink: CLILinkState = .missing
    /// Nil until the shell's PATH has been read once.
    @Published private(set) var cliPathCheck: CLIPathCheck?
    @Published private(set) var shellProfile: URL?
    @Published private(set) var streamDeck: StreamDeckPluginState = .notInstalled
    @Published private(set) var streamDeckBusy = false
    /// Nil in builds made from source, which have no updater.
    @Published private(set) var updates: UpdatePreferences?
    @Published var message: String?

    let services: AppServices
    let animations = AnimationLibrary.all
    let sleepAnimations = AnimationLibrary.sleepAnimations
    let profiles = AnimationProfiles.builtIn

    private var runtime: SidePulseRuntime { services.runtime }

    init(services: AppServices) {
        self.services = services
        settings = services.runtime.settings
    }

    /// Hooks are opt-in because reading them parses the agent config files.
    func reload(includeHooks: Bool) {
        assignIfChanged(\.settings, runtime.settings)
        assignIfChanged(\.devices, runtime.deviceInfos())
        assignIfChanged(\.firmwareUpdates, services.firmware.states)
        assignIfChanged(\.keepAwakeActive, runtime.keepAwakeActive)
        assignIfChanged(\.launchAtLogin, services.launchAtLoginEnabled)
        assignIfChanged(\.updates, services.updater?.preferences)
        if includeHooks { assignIfChanged(\.hooks, services.hookStates()) }
    }

    /// Avoids republishing (and re-rendering) unchanged values on every runtime update.
    private func assignIfChanged<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<SettingsModel, Value>,
                                                   _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    // MARK: Settings

    func update(_ body: @escaping (inout SidePulseSettings) -> Void) {
        body(&settings)
        runtime.updateSettings(body)
    }

    // MARK: Animations

    func animationID(for row: AnimationStateRow) -> String {
        settings.animationID(for: row.mode)
    }

    func setAnimation(_ id: String, for row: AnimationStateRow) {
        guard id != animationID(for: row) else { return }
        update { $0.setAnimation(id, for: row.mode) }
    }

    /// Matching built-in profile id, or "" for "Current".
    var profileSelection: String { settings.matchingProfile?.id ?? "" }

    func applyProfile(id: String) {
        guard id != profileSelection, let profile = profiles.first(where: { $0.id == id }) else { return }
        update { $0.apply(profile: profile) }
    }

    var canPreview: Bool {
        previewsAvailable && !settings.darkHours.isActive(at: Date())
    }

    private var previewsAvailable: Bool {
        devices.contains { $0.connected && $0.display == .agent }
    }

    var previewHelp: String {
        guard previewsAvailable else { return "Connect a device in Agent Status mode to preview." }
        return canPreview ? "Play this animation on connected devices for 3 seconds." : DarkHoursPresentation.previewsPaused
    }

    func preview(_ row: AnimationStateRow) {
        runtime.preview(animationID: animationID(for: row), seconds: 3)
    }

    func setSleepAnimation(_ id: String) {
        guard id != settings.sleepAnimationID else { return }
        update { $0.sleepAnimationID = id }
    }

    func previewSleepAnimation() {
        runtime.preview(animationID: settings.sleepAnimationID, seconds: 3)
    }

    // MARK: Devices

    func setDisplay(_ display: LedDisplay, for device: DeviceInfo) {
        guard display != device.display else { return }
        modifyDevice(device.id) { $0.display = display }
        runtime.setDeviceDisplay(display, deviceID: device.id)
    }

    func setBrightness(_ brightness: Int, for device: DeviceInfo) {
        guard brightness != device.brightness else { return }
        modifyDevice(device.id) { $0.brightness = brightness }
        runtime.setDeviceBrightness(brightness, deviceID: device.id)
    }

    func remove(_ device: DeviceInfo) {
        devices.removeAll { $0.id == device.id }
        runtime.removeDevice(id: device.id)
    }

    func upgradeFirmware(of device: DeviceInfo) {
        services.firmware.confirmAndInstall(deviceID: device.id)
    }

    private func modifyDevice(_ id: String, _ body: (inout DeviceInfo) -> Void) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        body(&devices[index])
    }

    // MARK: Hooks

    func perform(_ action: HookAction, provider: HookProvider) {
        guard !busyProviders.contains(provider) else { return }
        busyProviders.insert(provider)
        message = nil
        services.performHook(action, provider: provider) { [weak self] outcome in
            guard let self else { return }
            self.busyProviders.remove(provider)
            self.hookNotes[provider] = outcome.details
            self.message = outcome.message
            self.hooks = self.services.hookStates()
        }
    }

    func refreshHooks() {
        hooks = services.hookStates()
    }

    // MARK: Command line

    /// Keeps the last PATH result while checking again, so the note does not flicker each time Settings opens.
    func refreshCommandLine() {
        let state = services.cliLinkState()
        assignIfChanged(\.cliLink, state)
        assignIfChanged(\.shellProfile, services.shellProfile)
        guard state == .installed else { return }
        services.checkShellPATH { [weak self] check in
            self?.assignIfChanged(\.cliPathCheck, check)
        }
    }

    func installCLI() {
        do {
            let change = try services.installCLILink()
            message = CLILinkPresentation.installedMessage(change, home: services.paths.home)
        } catch {
            message = CLILinkPresentation.failureMessage(error)
        }
        refreshCommandLine()
        hooks = services.hookStates()
    }

    func addLocalBinToPATH() {
        guard let profile = shellProfile else { return }
        do {
            let changed = try ShellProfile.addLocalBin(to: profile)
            message = CLILinkPresentation.addedToPathMessage(profile: profile, changed: changed, home: services.paths.home)
            DiagnosticsLog.shared.log("settings: added ~/.local/bin to PATH in \(profile.path) (changed: \(changed))")
        } catch {
            message = CLILinkPresentation.pathFailureMessage(error)
        }
        refreshCommandLine()
    }

    // MARK: Stream Deck

    func refreshStreamDeck() {
        assignIfChanged(\.streamDeck, services.streamDeckState())
    }

    func performStreamDeck(_ action: HookAction) {
        guard !streamDeckBusy else { return }
        streamDeckBusy = true
        message = nil
        Task {
            do {
                message = StreamDeckPluginPresentation.resultMessage(action, restart: try await services.performStreamDeck(action))
            } catch {
                message = StreamDeckPluginPresentation.failureMessage(action, error: error)
            }
            streamDeckBusy = false
            refreshStreamDeck()
        }
    }

    // MARK: Updates

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        services.updater?.setAutomaticallyChecks(enabled)
        updates = services.updater?.preferences
    }

    func setAutomaticallyDownloadsUpdates(_ enabled: Bool) {
        services.updater?.setAutomaticallyDownloads(enabled)
        updates = services.updater?.preferences
    }

    func checkForUpdates() {
        services.updater?.checkForUpdates()
    }

    // MARK: Launch at login

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try services.setLaunchAtLogin(enabled)
            message = nil
        } catch {
            message = "Could not change Launch at Login: \(ErrorText.describe(error))"
        }
        launchAtLogin = services.launchAtLoginEnabled
    }
}
