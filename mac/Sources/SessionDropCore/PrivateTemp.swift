import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Temporary files that another local user cannot pre-create, read or redirect: a fresh
/// directory from mkdtemp (mode 0700, unpredictable name) and files opened with
/// O_CREAT|O_EXCL|O_NOFOLLOW, mode 0600. On Linux /tmp is shared, so names alone are not safe.
public enum PrivateTemp {
    /// Creates `<parent>/<prefix>XXXXXXXX` with mkdtemp. `parent` is created if missing.
    public static func makeDirectory(in parent: URL, prefix: String) throws -> URL {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var template = Array(parent.appendingPathComponent(prefix + "XXXXXXXX").path.utf8CString)
        let ok = template.withUnsafeMutableBufferPointer { buf -> Bool in
            mkdtemp(buf.baseAddress!) != nil
        }
        guard ok else { throw SessionDropError.local("mkdtemp in \(parent.path) failed: errno \(errno)") }
        let path = template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return URL(fileURLWithPath: path)
    }

    /// Opens a new file for writing; fails if anything (file or symlink) already exists there.
    public static func createFile(at url: URL) throws -> FileHandle {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw SessionDropError.local("cannot create \(url.path): errno \(errno)") }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Writes `data` to a new file (see `createFile`).
    public static func write(_ data: Data, to url: URL) throws {
        let fh = try createFile(at: url)
        defer { try? fh.close() }
        try fh.write(contentsOf: data)
    }
}
