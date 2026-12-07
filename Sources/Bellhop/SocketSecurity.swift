import Darwin
import Foundation

/// What both Unix-socket servers do to keep their socket and its directory owner-only without
/// touching the process umask, and without ever following a link at either path.
enum SocketSecurity {
    struct Failure: Error { let call: String; let code: Int32 }
    typealias Identity = (dev: dev_t, ino: ino_t)

    /// Makes `directory` a real directory, ours, with no group or other access. A missing one is
    /// created. A symlink, a file, or another owner's directory fails. One of ours that is wider
    /// than owner-only (the support directory is first made with the default mode) is narrowed
    /// through the descriptor, so a swap cannot redirect the change, and checked again.
    static func secureDirectory(_ directory: String) throws {
        try? FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure(call: "directory", code: errno) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure(call: "directory", code: errno) }
        guard info.st_uid == getuid() else { throw Failure(call: "directory", code: EACCES) }
        guard info.st_mode & 0o077 != 0 else { return }
        guard fchmod(fd, 0o700) == 0 else { throw Failure(call: "directory", code: errno) }
        guard fstat(fd, &info) == 0, info.st_mode & 0o077 == 0 else { throw Failure(call: "directory", code: EACCES) }
    }

    /// Narrows the socket just bound at `path` to 0600 by name, without following a link: a symlink
    /// swapped in since the bind is itself changed, never its target. Then requires that what is
    /// there is a socket, ours, owner-only, and returns its identity. Call it before `listen`.
    static func narrowAndVerify(_ path: String) throws -> Identity {
        guard fchmodat(AT_FDCWD, path, 0o600, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw Failure(call: "chmod", code: errno)
        }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0
        else { throw Failure(call: "path", code: EEXIST) }
        return (info.st_dev, info.st_ino)
    }

    /// Removes `path` only if it is still the file with this identity: a restarted or other
    /// instance, or something swapped in, may own the name now.
    static func unlinkIfSame(_ path: String, as identity: Identity) {
        var info = stat()
        if lstat(path, &info) == 0, info.st_dev == identity.dev, info.st_ino == identity.ino { unlink(path) }
    }
}
