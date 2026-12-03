import AppKit
import CoreState
import Darwin
import Foundation

/// Lets one Toastty process at a time use a state folder: the resolved
/// `ToasttyRuntimePaths.configDirectoryURL`, which is `~/.toastty` or a
/// runtime home.
///
/// Two processes on one state folder each load their own copy of the task
/// records, layout, watches and webhook outbox, resume the same agents, and
/// save whole files over each other. The app claims the folder before it
/// reads or changes anything in it, and a launch that cannot claim it quits.
///
/// The lock is the exclusive `flock` lock on `toastty.lock` in the folder,
/// which `open` takes with `O_EXLOCK`. Two open files conflict, also in one
/// process. A path alias of the folder opens the same file, so it meets the
/// same lock. The kernel drops
/// the lock when the process exits, also after a crash. The descriptor is
/// close-on-exec, so terminals and agents never keep it. The file stays in
/// place: a launch that removed it could lock a new file while the owner
/// still holds the old one.
///
/// Builds from before this lock never take it. So while no process holds the
/// lock, a live process that the runtime home's `instance.json` records, or
/// a live listener on one of the folder's own automation sockets, is such a
/// build, and the launch quits too. An older build that starts after a new
/// one still gets in: only the older build could stop that.
enum ToasttyStateDirectoryLock {
    static let lockFileName = "toastty.lock"

    /// What the owner writes in the lock file, so that a refused launch can
    /// name it and bring it forward.
    struct Owner: Codable, Equatable, Sendable {
        var processID: Int32
        var bundlePath: String
    }

    enum Claim: Equatable, Sendable {
        /// This process owns the folder. Keep `descriptor` open for the life
        /// of the process: closing it gives the folder away.
        case acquired(descriptor: Int32)
        /// Another process holds the lock. `owner` is nil when its record
        /// cannot be read, as in the moment before the owner writes it.
        case heldByAnotherToastty(owner: Owner?)
        /// No process holds the lock, but a Toastty from before the lock
        /// uses the folder.
        case servedByOlderToastty(OlderOwner)
        /// The lock cannot be taken, as on a file system without `flock`.
        /// Toastty starts without it, as builds before the lock did.
        case unavailable(reason: String)
    }

    /// A Toastty from before the lock that uses the folder.
    struct OlderOwner: Equatable, Sendable {
        /// Nil when the kernel does not report a socket's listener.
        var processID: Int32?
        /// What shows it: the folder's `instance.json`, or a live socket.
        var evidencePath: String
    }

    /// A socket that a Toastty on this folder binds.
    struct OwnSocket: Equatable, Sendable {
        var path: String
        /// For `events-v1-<pid>.sock`, the process that binds it: the app
        /// names the file after itself.
        var processID: Int32?
    }

    /// Takes the folder's lock without waiting. `findOlderOwner` runs only
    /// once this process holds the lock, so that no new build can start
    /// between its check and this launch.
    static func claim(
        stateDirectoryURL: URL,
        owner: Owner,
        findOlderOwner: () -> OlderOwner?,
        fileManager: FileManager = .default
    ) -> Claim {
        do {
            try fileManager.createDirectory(at: stateDirectoryURL, withIntermediateDirectories: true)
        } catch {
            return .unavailable(reason: "cannot create \(stateDirectoryURL.path): \(error.localizedDescription)")
        }
        let lockPath = stateDirectoryURL.appending(path: lockFileName, directoryHint: .notDirectory).path
        // Swift's `flock` names the C struct, so the lock comes with `open`.
        let descriptor = Darwin.open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else {
            let errorNumber = errno
            guard errorNumber == EWOULDBLOCK else {
                return .unavailable(reason: "cannot lock \(lockPath): \(Self.errorText(errorNumber))")
            }
            return .heldByAnotherToastty(owner: readOwner(lockPath: lockPath))
        }
        if let olderOwner = findOlderOwner() {
            Darwin.close(descriptor)
            return .servedByOlderToastty(olderOwner)
        }
        writeOwner(owner, descriptor: descriptor)
        return .acquired(descriptor: descriptor)
    }

    /// A Toastty from before the lock that uses this state folder: the
    /// process that a runtime home's `instance.json` records, whatever socket
    /// it took, or else the listener on one of the folder's own sockets.
    static func olderOwner(
        runtimePaths: ToasttyRuntimePaths,
        environment: [String: String],
        fileManager: FileManager = .default
    ) -> OlderOwner? {
        if let instanceFileURL = runtimePaths.instanceFileURL,
           let recorded = ToasttyRuntimeInstanceRecorder.recordedLaunch(at: instanceFileURL, fileManager: fileManager),
           isRunning(recorded) {
            return OlderOwner(processID: recorded.processID, evidencePath: instanceFileURL.path)
        }
        return listeningOlderOwner(
            among: ownSockets(runtimePaths: runtimePaths, environment: environment, fileManager: fileManager)
        )
    }

    /// Whether the recorded process still runs. A process ID that a later
    /// process reuses belongs to one that started after the recorded launch.
    static func isRunning(_ recorded: ToasttyRuntimeInstanceRecorder.RecordedLaunch) -> Bool {
        guard recorded.processID > 0, recorded.processID != getpid() else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            proc_pidinfo(recorded.processID, PROC_PIDTBSDINFO, 0, $0, size)
        }
        guard result == size else { return false }
        // `launchedAt` keeps whole seconds; the launch wrote it after start.
        return TimeInterval(info.pbi_start_tvsec) <= recorded.launchedAt.timeIntervalSince1970 + 1
    }

    static func listeningOlderOwner(among sockets: [OwnSocket]) -> OlderOwner? {
        for socket in sockets {
            guard case .live(let listenerProcessID) = AutomationSocketServer.socketBindingAvailability(for: socket.path) else {
                continue
            }
            // Another process on a per-process name took the path from
            // `TOASTTY_SOCKET_PATH`, which can be another folder's socket.
            if let expected = socket.processID, let listenerProcessID, listenerProcessID != expected {
                continue
            }
            return OlderOwner(processID: listenerProcessID, evidencePath: socket.path)
        }
        return nil
    }

    /// The sockets that a Toastty on this state folder binds by default,
    /// whether or not it takes the lock: in a runtime home's socket
    /// directory, the stable `events-v1.sock` and the `events-v1-<pid>.sock`
    /// of a second process; for the shared user state, the
    /// `events-v1-<pid>.sock` of each process. A path set with
    /// `TOASTTY_SOCKET_PATH` can be another folder's socket, as in a terminal
    /// of that folder's app, so it is not one of them.
    static func ownSockets(
        runtimePaths: ToasttyRuntimePaths,
        environment: [String: String],
        fileManager: FileManager = .default
    ) -> [OwnSocket] {
        let runtimeSocketDirectoryURL = runtimePaths.automationSocketFileURL?.deletingLastPathComponent()
        let directoryURL = runtimeSocketDirectoryURL
            ?? AutomationSocketLocator.socketDirectoryURL(environment: environment)
        guard let names = try? fileManager.contentsOfDirectory(atPath: directoryURL.path) else {
            return []
        }
        return names.sorted().compactMap { name in
            let path = directoryURL.appending(path: name, directoryHint: .notDirectory).path
            switch serverSocketKind(name) {
            case .stable:
                return runtimeSocketDirectoryURL == nil ? nil : OwnSocket(path: path, processID: nil)
            case .perProcess(let processID):
                // A crash leaves its socket behind. Skip the sockets of
                // processes that are gone without probing each one.
                return isProcessAlive(processID) ? OwnSocket(path: path, processID: processID) : nil
            case nil:
                return nil
            }
        }
    }

    enum ServerSocketKind: Equatable {
        case stable
        case perProcess(Int32)
    }

    static func serverSocketKind(_ name: String) -> ServerSocketKind? {
        if name == "events-v1.sock" {
            return .stable
        }
        guard name.hasPrefix("events-v1-"), name.hasSuffix(".sock") else {
            return nil
        }
        let digits = name.dropFirst("events-v1-".count).dropLast(".sock".count)
        guard digits.isEmpty == false,
              digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let processID = Int32(digits) else {
            return nil
        }
        return .perProcess(processID)
    }

    private static func isProcessAlive(_ processID: Int32) -> Bool {
        processID > 0 && (Darwin.kill(processID, 0) == 0 || errno == EPERM)
    }

    private static func readOwner(lockPath: String) -> Owner? {
        let descriptor = Darwin.open(lockPath, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = buffer.withUnsafeMutableBytes { bytes in
            Darwin.pread(descriptor, bytes.baseAddress, bytes.count, 0)
        }
        guard count > 0 else { return nil }
        return try? JSONDecoder().decode(Owner.self, from: Data(buffer.prefix(count)))
    }

    private static func writeOwner(_ owner: Owner, descriptor: Int32) {
        guard let data = try? JSONEncoder().encode(owner) else { return }
        _ = Darwin.ftruncate(descriptor, 0)
        _ = data.withUnsafeBytes { bytes in
            Darwin.pwrite(descriptor, bytes.baseAddress, bytes.count, 0)
        }
    }

    private static func errorText(_ errorNumber: Int32) -> String {
        String(cString: strerror(errorNumber))
    }
}

/// Tells the user why a launch quits when another Toastty uses its state
/// folder, and offers to bring that copy forward.
@MainActor
enum ToasttyStateDirectoryInUseNotice {
    struct Content: Equatable {
        var message: String
        var details: String
        /// The running copy to bring forward, when it can be found.
        var runningProcessID: Int32?
    }

    static let title = "Toastty Is Already Running"

    static func content(
        claim: ToasttyStateDirectoryLock.Claim,
        stateDirectoryPath: String,
        runningBundlePath: (Int32) -> String?
    ) -> Content? {
        let message = "Another copy of Toastty uses the same saved state, in \(stateDirectoryPath). "
            + "Two copies would resume the same agents and save over each other's tasks, so this copy quits."
        switch claim {
        case .acquired, .unavailable:
            return nil
        case .heldByAnotherToastty(let owner):
            // The record can name a process that quit, or whose ID another
            // app now has: bring it forward only while that ID still runs
            // the recorded app.
            guard let owner,
                  let bundlePath = runningBundlePath(owner.processID),
                  bundlePath == owner.bundlePath else {
                return Content(message: message, details: "", runningProcessID: nil)
            }
            return Content(
                message: message,
                details: "Running copy: \(bundlePath), process \(owner.processID).",
                runningProcessID: owner.processID
            )
        case .servedByOlderToastty(let olderOwner):
            let processID = olderOwner.processID
            let olderBuild = "The running copy is an older Toastty that does not lock its saved state. Quit it before you open this copy."
            guard let processID, let bundlePath = runningBundlePath(processID) else {
                return Content(message: message, details: olderBuild, runningProcessID: nil)
            }
            return Content(
                message: message,
                details: "Running copy: \(bundlePath), process \(processID). \(olderBuild)",
                runningProcessID: processID
            )
        }
    }

    /// How long the notice waits for an answer before this launch quits
    /// anyway, so that a notice that nobody sees cannot keep the process.
    static let noticeTimeout: CFTimeInterval = 120

    /// Shows the notice before the app has finished launching, and returns
    /// once the user answers it or it times out; the caller then quits. It
    /// is a system notice: an `NSAlert` run from `App.init` gets no window,
    /// so it never shows and its modal loop never ends.
    static func present(_ content: Content) {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        application.activate()

        let runningApplication = content.runningProcessID.flatMap {
            NSRunningApplication(processIdentifier: $0)
        }
        let text = [content.message, content.details]
            .filter { $0.isEmpty == false }
            .joined(separator: "\n\n")
        var response: CFOptionFlags = 0
        let result = CFUserNotificationDisplayAlert(
            noticeTimeout,
            CFOptionFlags(kCFUserNotificationCautionAlertLevel),
            nil,
            nil,
            nil,
            title as CFString,
            text as CFString,
            (runningApplication == nil ? "Quit" : "Show Running Toastty") as CFString,
            runningApplication == nil ? nil : "Quit" as CFString,
            nil,
            &response
        )
        // The low bits hold the button; a timeout answers "cancel".
        guard result == 0,
              let runningApplication,
              response & 0x3 == CFOptionFlags(kCFUserNotificationDefaultResponse) else {
            return
        }
        application.yieldActivation(to: runningApplication)
        runningApplication.activate(options: [.activateAllWindows])
        // Best effort. When the alert closes, macOS gives focus back to the app
        // that was in front before it. Sometimes that undoes this request, and
        // macOS then refuses further requests from this copy. Wait a short time
        // for the switch before this copy exits.
        let deadline = Date().addingTimeInterval(2)
        while runningApplication.isActive == false, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    static func runningBundlePath(processID: Int32) -> String? {
        NSRunningApplication(processIdentifier: processID)?.bundleURL?.path
    }
}
