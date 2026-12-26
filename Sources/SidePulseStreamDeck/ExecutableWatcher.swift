import Foundation

/// Notices when an update replaces the running plugin's binary, or when its app moved.
struct ExecutableWatcher {
    static let interval: TimeInterval = 5

    struct Identity: Equatable {
        /// A moved app keeps its inode, but this process would still look for the CLI in the old place.
        var path: String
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
        return Identity(path: URL(fileURLWithPath: path).resolvingSymlinksInPath().path,
                        device: info.st_dev, inode: info.st_ino, modified: info.st_mtimespec.tv_sec)
    }
}
