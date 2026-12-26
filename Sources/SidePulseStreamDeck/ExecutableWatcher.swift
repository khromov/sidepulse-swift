import Foundation

/// Notices when a SidePulse update replaces the running plugin's binary.
struct ExecutableWatcher {
    static let interval: TimeInterval = 5

    struct Identity: Equatable {
        var device: dev_t
        var inode: ino_t
        var modified: Int
    }

    let path: String
    private var current: Identity?
    private var candidate: Identity?

    init(path: String) {
        self.path = path
        current = Self.identity(of: path)
    }

    /// True once two checks in a row see the same new file, so a half-copied app is never started.
    mutating func wasReplaced() -> Bool {
        guard let found = Self.identity(of: path) else { return false }
        guard let current else {
            self.current = found
            return false
        }
        guard found != current else {
            candidate = nil
            return false
        }
        defer { candidate = found }
        return candidate == found
    }

    private static func identity(of path: String) -> Identity? {
        var info = stat()
        guard stat(path, &info) == 0, access(path, X_OK) == 0 else { return nil }
        return Identity(device: info.st_dev, inode: info.st_ino, modified: info.st_mtimespec.tv_sec)
    }
}
