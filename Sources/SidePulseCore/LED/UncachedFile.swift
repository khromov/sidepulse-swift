import Darwin
import Foundation

/// Reads a device file past the page cache, so every read reaches the card.
struct UncachedFile {
    static let blockSize = 512

    let size: Int
    private let fd: Int32
    private let path: String
    private let buffer: UnsafeMutableRawPointer
    private let mapping: UnsafeMutableRawPointer?

    static func reading<T>(_ url: URL, _ body: (UncachedFile) throws -> T) throws -> T {
        let path = url.path
        guard let fd = try LedWriter.openRegularFile(path, flags: O_RDONLY) else {
            errno = ENOENT
            throw FileUtil.posixError("Could not open \(path)")
        }
        defer { close(fd) }
        guard fcntl(fd, F_NOCACHE, 1) != -1, fcntl(fd, F_RDAHEAD, 0) != -1 else {
            throw FileUtil.posixError("Could not bypass the cache for \(path)")
        }
        // Despite F_NOCACHE, a read into an unaligned buffer goes through the cache.
        var allocated: UnsafeMutableRawPointer?
        let failure = posix_memalign(&allocated, Int(getpagesize()), Int(getpagesize()))
        guard failure == 0, let buffer = allocated else {
            errno = failure
            throw FileUtil.posixError("Could not read \(path)")
        }
        defer { free(buffer) }

        var info = stat()
        guard fstat(fd, &info) == 0 else { throw FileUtil.posixError("Could not read \(path)") }
        let size = Int(info.st_size)
        var mapping: UnsafeMutableRawPointer?
        if size > 0 {
            mapping = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0)
            guard mapping != MAP_FAILED else { throw FileUtil.posixError("Could not map \(path)") }
        }
        defer { if let mapping { munmap(mapping, size) } }
        return try body(UncachedFile(size: size, fd: fd, path: path, buffer: buffer, mapping: mapping))
    }

    /// F_NOCACHE does not evict pages that an earlier cached read (Finder, `cat`) left behind.
    func dropCache() throws {
        // The mapping is never touched, which would read the pages back in.
        guard let mapping, msync(mapping, size, MS_INVALIDATE) != 0 else { return }
        throw FileUtil.posixError("Could not drop the cached copy of \(path)")
    }

    func readBlock(at offset: Int) throws -> Data {
        while true {
            let count = pread(fd, buffer, Self.blockSize, off_t(offset))
            if count >= 0 { return Data(bytes: buffer, count: count) }
            guard errno == EINTR else { throw FileUtil.posixError("Could not read \(path)") }
        }
    }

    /// Held until the file is closed; false when another process still holds it after `timeout`.
    func lock(timeout: TimeInterval) throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw FileUtil.posixError("Could not lock \(path)") }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            usleep(10_000)
        }
        return true
    }
}
