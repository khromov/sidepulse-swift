import Foundation

/// What Stream Deck's plugin folder holds for SidePulse, seen from the running app.
public enum StreamDeckPluginState: Sendable, Equatable {
    case installed
    case notInstalled
    /// Written by another version or copy of SidePulse.app.
    case outdated
    /// Something the app did not write, such as a `streamdeck link`; `target` is nil when it is not a symlink.
    case foreign(target: String?)
    case streamDeckMissing
    /// The running binary is not in a SidePulse.app that can be linked (a SwiftPM build, or a translocated app).
    case unavailable(reason: String)
}

public struct StreamDeckPluginUnavailable: Error, LocalizedError, Equatable {
    public var reason: String
    public var errorDescription: String? { reason }
}

/// Registers the plugin bundled in SidePulse.app with Stream Deck. The folder holds only a copy of the manifest
/// and links into the app, so an app update also updates the plugin.
public enum StreamDeckPlugin {
    public static let uuid = "io.sidepulse.swift.streamdeck"
    public static let executableName = "sidepulse-streamdeck"
    public static let notInAppMessage = "The Stream Deck plugin can only be installed by SidePulse.app."
    static let manifestName = "manifest.json"
    public static let executableLink = "bin/\(executableName)"

    struct Contents {
        var manifest: Data
        /// Path in the plugin folder and the file or folder in SidePulse.app it links to.
        var links: [(path: String, target: String)]
    }

    static func bundledContents(runningExecutable: String) -> Contents? {
        guard !HookCLIPath.isTranslocated(runningExecutable),
              let bundle = HookCLIPath.enclosingBundle(of: runningExecutable) else { return nil }
        let executable = bundle.appendingPathComponent("Contents/Helpers/\(executableName)")
        let resources = bundle.appendingPathComponent("Contents/Resources/StreamDeck", isDirectory: true)
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              let manifest = try? Data(contentsOf: resources.appendingPathComponent(manifestName)) else { return nil }
        return Contents(manifest: manifest, links: [
            (executableLink, executable.path),
            ("imgs", resources.appendingPathComponent("imgs").path),
            ("ui", resources.appendingPathComponent("ui").path),
        ])
    }

    public static func state(paths: SidePulsePaths,
                             runningExecutable: String = SidePulsePaths.currentExecutablePath) -> StreamDeckPluginState {
        guard let contents = bundledContents(runningExecutable: runningExecutable) else {
            return .unavailable(reason: unavailableReason(runningExecutable))
        }
        return state(paths: paths, contents: contents)
    }

    static func state(paths: SidePulsePaths, contents: Contents) -> StreamDeckPluginState {
        let folder = paths.streamDeckPluginDir
        guard let type = fileType(folder) else {
            return isDirectory(paths.streamDeckDir) ? .notInstalled : .streamDeckMissing
        }
        guard type == S_IFDIR else { return .foreign(target: linkTarget(folder)) }
        guard let executable = linkTarget(folder.appendingPathComponent(executableLink)),
              executable.hasSuffix(".app/Contents/Helpers/\(executableName)") else { return .foreign(target: nil) }
        let current = (try? Data(contentsOf: folder.appendingPathComponent(manifestName))) == contents.manifest
            && contents.links.allSatisfy { linkTarget(folder.appendingPathComponent($0.path)) == $0.target }
        return current ? .installed : .outdated
    }

    public static func install(paths: SidePulsePaths,
                               runningExecutable: String = SidePulsePaths.currentExecutablePath) throws {
        guard let contents = bundledContents(runningExecutable: runningExecutable) else {
            throw StreamDeckPluginUnavailable(reason: unavailableReason(runningExecutable))
        }
        try write(contents, to: paths.streamDeckPluginDir)
    }

    /// Returns whether an outdated plugin was rewritten; a missing or foreign one is left to Install.
    public static func updateAtLaunch(paths: SidePulsePaths,
                                      runningExecutable: String = SidePulsePaths.currentExecutablePath) throws -> Bool {
        guard let contents = bundledContents(runningExecutable: runningExecutable),
              state(paths: paths, contents: contents) == .outdated else { return false }
        try write(contents, to: paths.streamDeckPluginDir)
        return true
    }

    /// Removes only the folder and its links, never what they point at.
    public static func uninstall(paths: SidePulsePaths) throws {
        guard fileType(paths.streamDeckPluginDir) != nil else { return }
        try FileManager.default.removeItem(at: paths.streamDeckPluginDir)
    }

    /// Swaps the finished folder in with one rename, because Stream Deck may start the plugin at any moment.
    private static func write(_ contents: Contents, to folder: URL) throws {
        let fm = FileManager.default
        // No .sdPlugin suffix, so Stream Deck never takes it for a plugin.
        let staged = folder.deletingLastPathComponent().appendingPathComponent(".\(uuid).\(getpid()).tmp", isDirectory: true)
        try? fm.removeItem(at: staged)
        defer { try? fm.removeItem(at: staged) }
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        try contents.manifest.write(to: staged.appendingPathComponent(manifestName))
        for link in contents.links {
            let url = staged.appendingPathComponent(link.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: url.path, withDestinationPath: link.target)
        }
        let flags = fileType(folder) == nil ? UInt32(RENAME_EXCL) : UInt32(RENAME_SWAP)
        guard renamex_np(staged.path, folder.path, flags) == 0 else {
            throw FileUtil.posixError("could not create \(folder.path)")
        }
    }

    private static func unavailableReason(_ runningExecutable: String) -> String {
        HookCLIPath.isTranslocated(runningExecutable) ? HookCLIPath.translocatedMessage : notInAppMessage
    }

    private static func fileType(_ url: URL) -> mode_t? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    private static func linkTarget(_ url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}
