import Darwin
import Foundation

package enum UsageConsent: String {
    case claudeCost = "claude-cost-enabled"
    case providerDetails = "provider-details-enabled"

    package func marker(in directory: URL) -> URL {
        directory.appendingPathComponent(rawValue)
    }

    private func isOwnedDirectory(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid()
    }

    package func isEnabled(in directory: URL) -> Bool {
        var info = stat()
        guard lstat(directory.path, &info) == 0, isOwnedDirectory(info),
              info.st_mode & 0o077 == 0 else { return false }
        return lstat(marker(in: directory).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG &&
            info.st_uid == geteuid() && info.st_mode & 0o077 == 0 && info.st_size == 0
    }

    @discardableResult
    package func setEnabled(_ enabled: Bool, in directory: URL) -> Bool {
        if enabled {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0 else { return !enabled && errno == ENOENT }
        guard isOwnedDirectory(info) else { return false }
        let path = marker(in: directory).path
        if enabled {
            guard info.st_mode & 0o077 == 0 else { return false }
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            if fd >= 0 { close(fd) }
            return isEnabled(in: directory)
        } else {
            guard info.st_mode & 0o022 == 0 else { return false }
            return unlink(path) == 0 || errno == ENOENT
        }
    }
}
