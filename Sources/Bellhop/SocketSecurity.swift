import Darwin
import Foundation

/// What both Unix-socket servers do to keep their socket and its directory owner-only without
/// touching the process umask, and without ever following a link at either path.
enum SocketSecurity {
    struct Failure: Error { let call: String; let code: Int32 }
    typealias Identity = (dev: dev_t, ino: ino_t)
    /// Changes the mode of `path` by name, never through a link. A parameter so a test can make it fail.
    typealias ChmodCall = (String, mode_t) -> Int32
    static let chmodByName: ChmodCall = { fchmodat(AT_FDCWD, $0, $1, AT_SYMLINK_NOFOLLOW) }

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
    static func narrowAndVerify(_ path: String, chmod: ChmodCall = chmodByName) throws -> Identity {
        guard chmod(path, 0o600) == 0 else {
            throw Failure(call: "chmod", code: errno)
        }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid(),
              info.st_mode & 0o077 == 0
        else { throw Failure(call: "path", code: EEXIST) }
        return (info.st_dev, info.st_ino)
    }

    /// What `narrowAndVerifyRelyingOnDirectory` found. `note` is set when the socket is not owner-only
    /// and the owner-only directory around it is what keeps others out.
    struct Narrowed {
        let identity: Identity
        let note: String?
    }

    /// Like `narrowAndVerify`, for a socket whose loss would break the app, on a filesystem that may not
    /// support the mode change. If the change fails only as unsupported (ENOTSUP, EOPNOTSUPP, EPERM on
    /// a socket that is ours), or does not stick, and the directory holding the socket is a real
    /// directory of ours with no group or other bits, nothing else can reach the socket by name, so it
    /// goes on. A link, a non-socket, another owner's file, any other chmod error, or a directory that
    /// is not owner-only still fails.
    static func narrowAndVerifyRelyingOnDirectory(_ path: String, chmod: ChmodCall = chmodByName) throws -> Narrowed {
        let chmodResult = chmod(path, 0o600)
        let chmodCode = errno
        let unsupported = [ENOTSUP, EOPNOTSUPP, EPERM].contains(chmodCode)
        guard chmodResult == 0 || unsupported else { throw Failure(call: "chmod", code: chmodCode) }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid()
        else { throw Failure(call: "path", code: EEXIST) }
        let identity: Identity = (info.st_dev, info.st_ino)
        guard info.st_mode & 0o077 != 0 else { return Narrowed(identity: identity, note: nil) }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent().path
        guard isOwnerOnlyDirectory(directory) else {
            if chmodResult != 0 { throw Failure(call: "chmod", code: chmodCode) }
            throw Failure(call: "path", code: EEXIST)
        }
        let reason = chmodResult != 0 ? "the mode change failed (error \(chmodCode))" : "the mode change did not take"
        return Narrowed(identity: identity, note: "\(reason); relying on the owner-only directory \(directory)")
    }

    /// Read only: `directory` is a real directory (not a link), ours, with no group or other access.
    static func isOwnerOnlyDirectory(_ directory: String) -> Bool {
        let fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_uid == getuid() && info.st_mode & 0o077 == 0
    }

    /// Removes `path` only if it is still the file with this identity: a restarted or other
    /// instance, or something swapped in, may own the name now.
    static func unlinkIfSame(_ path: String, as identity: Identity) {
        var info = stat()
        if lstat(path, &info) == 0, info.st_dev == identity.dev, info.st_ino == identity.ino { unlink(path) }
    }
}
