import Foundation
#if os(Linux)
import Glibc
#endif

/// One snapshot of the directory entry, including a symlink even if its target
/// is missing. Readers keep their own offsets and never share stale snapshots.
struct FileItemMetadata: Sendable {
    struct Identity: Equatable, Sendable {
        let deviceNumber: UInt64
        let fileNumber: UInt64
    }

    let identity: Identity?
    let byteCount: UInt64
    let modificationDate: Date?
    let creationDate: Date?
    let type: FileAttributeType
    #if os(Linux)
    let permissions: Int
    #endif

    /// Plugin validation walks every entry, sometimes several times per launch.
    /// On Linux even URL resource values can trigger NSS ownership lookups.
    static func entryType(at url: URL) throws -> FileAttributeType {
        #if os(Linux)
        return try FileItemMetadata(reading: url.path).type
        #else
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
        if values.isSymbolicLink == true { return .typeSymbolicLink }
        if values.isRegularFile == true { return .typeRegular }
        if values.isDirectory == true { return .typeDirectory }
        return .typeUnknown
        #endif
    }

    init?(path: String) {
        try? self.init(reading: path)
    }

    init(reading path: String) throws {
        #if os(Linux)
        // Foundation also resolves the owner and group via NSS on every
        // attributesOfItem call. lstat preserves its no-follow semantics.
        var info = stat()
        guard !path.utf8.contains(0) else { throw POSIXError(.EINVAL) }
        guard lstat(path, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        identity = Identity(deviceNumber: UInt64(info.st_dev), fileNumber: UInt64(info.st_ino))
        byteCount = UInt64(clamping: info.st_size)
        modificationDate = Self.date(info.st_mtim)
        // Swift Foundation on Linux reports the inode change time here.
        creationDate = Self.date(info.st_ctim)
        permissions = Int(info.st_mode & 0o7777)
        switch info.st_mode & S_IFMT {
        case S_IFREG: type = .typeRegular
        case S_IFDIR: type = .typeDirectory
        case S_IFLNK: type = .typeSymbolicLink
        default: type = .typeUnknown
        }
        #else
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        if let device = attributes[.systemNumber] as? NSNumber,
           let inode = attributes[.systemFileNumber] as? NSNumber {
            identity = Identity(deviceNumber: device.uint64Value, fileNumber: inode.uint64Value)
        } else {
            identity = nil
        }
        byteCount = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        modificationDate = attributes[.modificationDate] as? Date
        creationDate = attributes[.creationDate] as? Date
        type = attributes[.type] as? FileAttributeType ?? .typeUnknown
        #endif
    }

    #if os(Linux)
    private static func date(_ time: timespec) -> Date {
        // Add the fractional seconds after converting epochs to avoid rounding twice.
        let seconds = TimeInterval(time.tv_sec) - Date.timeIntervalBetween1970AndReferenceDate
        return Date(timeIntervalSinceReferenceDate: seconds + TimeInterval(time.tv_nsec) / 1_000_000_000)
    }
    #endif
}
