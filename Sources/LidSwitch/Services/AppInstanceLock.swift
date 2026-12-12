import Darwin
import Foundation
import LidSwitchCore

/// One GUI owner per user, including launches from different app copies.
/// Keep the descriptor open for the app's lifetime. Never unlink the lock:
/// replacing its inode would let a second process lock a different file.
final class AppInstanceLock {
    static let directoryName = ".lidswitch-instance"
    static let fileName = "gui.lock"

    enum Failure: Swift.Error {
        case unsafeLocation
        case systemCall(String, Int32)
    }

    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        // close also releases flock after an ordinary exit; the kernel does
        // the same on a crash or SIGKILL. There is no PID file to go stale.
        close(descriptor)
    }

    /// nil means another GUI already owns the lock. Other failures fail closed.
    static func acquireForCurrentUser() throws -> AppInstanceLock? {
        try withHome { try acquire(in: $0) }
    }

    private static func withHome<T>(_ body: (Int32) throws -> T) throws -> T {
        guard getuid() == geteuid(),
              let account = getpwuid(getuid()), let rawHome = account.pointee.pw_dir
        else { throw Failure.unsafeLocation }
        // Use the account database, never HOME, TMPDIR, or a bundle-relative
        // location: those could give different app copies different locks.
        let home = String(cString: rawHome)
        guard home.hasPrefix("/"), home != "/" else { throw Failure.unsafeLocation }
        let homeDescriptor = open(home, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard homeDescriptor >= 0 else { throw Failure.systemCall("open home", errno) }
        defer { close(homeDescriptor) }
        return try body(homeDescriptor)
    }

    /// Descriptor-based entry point also lets fixtures stay inside TestSandbox.
    static func acquire(in parentDirectory: Int32) throws -> AppInstanceLock? {
        try openVerified(in: parentDirectory, name: fileName) { file in
            guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                if code == EWOULDBLOCK || code == EAGAIN { return false }
                throw Failure.systemCall("lock instance", code)
            }
            return true
        }
    }

    /// SMAppService can report enabled before launchd accepts a replacement
    /// executable. Only the observer holds this byte-range lock. The build
    /// selects one byte in the same empty file, even across many upgrades.
    /// The kernel drops it when the observer exits. No PID is written to disk.
    static func markObserverReady(_ policy: SessionPowerPolicy) throws -> AppInstanceLock? {
        try withHome { try markObserverReady(policy, in: $0) }
    }

    static func markObserverReady(_ policy: SessionPowerPolicy, in parent: Int32) throws -> AppInstanceLock? {
        try openVerified(in: parent, name: observerName(policy)) { file in
            var range = try observerRange()
            guard fcntl(file, F_SETLK, &range) == 0 else {
                let code = errno
                if code == EACCES || code == EAGAIN { return false }
                throw Failure.systemCall("mark observer ready", code)
            }
            return true
        }
    }

    /// Called by the GUI only. POSIX record locks belong to a process, so
    /// querying from the observer itself would drop its lock on close.
    static func observerPID(_ policy: SessionPowerPolicy) throws -> pid_t? {
        try withHome { try observerPID(policy, in: $0) }
    }

    static func observerPID(_ policy: SessionPowerPolicy, in parent: Int32) throws -> pid_t? {
        var range = try observerRange()
        let descriptor = try openVerified(in: parent, name: observerName(policy)) { file in
            guard fcntl(file, F_GETLK, &range) == 0 else {
                throw Failure.systemCall("check observer", errno)
            }
            return true
        }
        guard descriptor != nil, range.l_type != F_UNLCK else { return nil }
        guard range.l_type == F_WRLCK, range.l_pid > 1, range.l_len == 1,
              range.l_start == (try observerRange()).l_start else { throw Failure.unsafeLocation }
        return range.l_pid
    }

    private static func observerName(_ policy: SessionPowerPolicy) -> String {
        "observer-\(policy.rawValue).lock"
    }

    private static func observerRange() throws -> Darwin.flock {
        guard let build = off_t(ReleaseIdentity.appBuild), build > 0 else { throw Failure.unsafeLocation }
        var range = Darwin.flock()
        range.l_type = Int16(F_WRLCK)
        range.l_whence = Int16(SEEK_SET)
        range.l_start = build
        range.l_len = 1
        return range
    }

    private static func openVerified(in parentDirectory: Int32, name fileName: String,
                                     perform: (Int32) throws -> Bool) throws -> AppInstanceLock? {
        var parent = stat()
        guard fstat(parentDirectory, &parent) == 0,
              parent.st_mode & S_IFMT == S_IFDIR,
              parent.st_uid == getuid(), parent.st_mode & 0o022 == 0
        else { throw Failure.unsafeLocation }

        if mkdirat(parentDirectory, directoryName, 0o700) != 0, errno != EEXIST {
            throw Failure.systemCall("mkdir instance directory", errno)
        }
        let directory = openat(parentDirectory, directoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Failure.systemCall("open instance directory", errno) }
        defer { close(directory) }
        var directoryStatus = stat()
        var directoryEntry = stat()
        guard fstat(directory, &directoryStatus) == 0,
              directoryStatus.st_mode == (S_IFDIR | 0o700),
              directoryStatus.st_uid == getuid(), directoryStatus.st_nlink >= 2,
              fstatat(parentDirectory, directoryName, &directoryEntry, AT_SYMLINK_NOFOLLOW) == 0,
              sameInode(directoryStatus, directoryEntry)
        else { throw Failure.unsafeLocation }

        // NONBLOCK prevents an unsafe pre-existing FIFO from hanging startup.
        // CLOEXEC prevents a subsequently launched helper retaining ownership.
        let file = openat(directory, fileName, O_RDWR | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Failure.systemCall("open instance lock", errno) }
        var transferred = false
        defer { if !transferred { close(file) } }
        var status = stat()
        guard fstat(file, &status) == 0, isPrivateLockFile(status)
        else { throw Failure.unsafeLocation }

        guard try perform(file) else { return nil }
        var boundFile = stat()
        var boundDirectory = stat()
        guard fstatat(directory, fileName, &boundFile, AT_SYMLINK_NOFOLLOW) == 0,
              sameInode(status, boundFile), isPrivateLockFile(boundFile),
              fstatat(parentDirectory, directoryName, &boundDirectory, AT_SYMLINK_NOFOLLOW) == 0,
              sameInode(directoryStatus, boundDirectory)
        else { throw Failure.unsafeLocation }
        transferred = true
        return AppInstanceLock(descriptor: file)
    }

    static func isPrivateLockFile(_ status: stat) -> Bool {
        status.st_mode == (S_IFREG | 0o600)
            && status.st_uid == getuid() && status.st_nlink == 1
    }

    private static func sameInode(_ opened: stat, _ entry: stat) -> Bool {
        // APFS directory link counts include entries, so creating gui.lock
        // changes that count without replacing or weakening the directory.
        // Regular-file link counts are checked by isPrivateLockFile instead.
        opened.st_dev == entry.st_dev && opened.st_ino == entry.st_ino
            && opened.st_uid == entry.st_uid && opened.st_mode == entry.st_mode
    }
}
