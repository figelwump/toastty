import Darwin
import Foundation

/// What to run for one agent process that the host exchanges lines with: the
/// command, its arguments, its environment and its working directory.
public struct AgentProcessLaunch: Equatable, Sendable {
    public var executablePath: String
    public var arguments: [String]
    public var environment: [String: String]
    public var directory: String

    public init(executablePath: String, arguments: [String], environment: [String: String], directory: String) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
        self.directory = directory
    }
}

/// Runs one process and exchanges lines with it: each line that the process
/// writes to its standard output comes to `onEvent`, and `write` gives it one
/// line on its standard input. The end of the process comes last, once, with
/// the end of what it wrote to its standard error.
///
/// `onEvent` runs on a private queue, in the order of the output.
public final class AgentLineProcess: @unchecked Sendable {
    public enum Event: Equatable, Sendable {
        case line(String)
        case exited(status: Int32, errorOutput: String)
    }

    private let launch: AgentProcessLaunch
    private let onEvent: @Sendable (Event) -> Void
    private let process = Process()
    private let inputPipe = Pipe()
    private let outputPipe = Pipe()
    private let errorPipe = Pipe()
    private let eventQueue = DispatchQueue(label: "toastty.agent-line-process.events")
    private let writeQueue = DispatchQueue(label: "toastty.agent-line-process.input")
    private let lock = NSLock()
    private var isRunning = false
    private var pendingOutput = Data()
    private var errorOutput = Data()
    private var outputEnded = false
    private var errorEnded = false
    private var exitStatus: Int32?
    private var didReportExit = false
    private var orphanGuard: ChildProcessOrphanGuard?
    private var outputReader: PipeReader?
    private var errorReader: PipeReader?

    private static let errorOutputLimit = 16 * 1024
    /// A line longer than this is not a message that this host reads. It is
    /// dropped, so that a broken process cannot fill the app's memory.
    private static let lineLimit = 32 * 1024 * 1024

    public init(launch: AgentProcessLaunch, onEvent: @escaping @Sendable (Event) -> Void) {
        self.launch = launch
        self.onEvent = onEvent
    }

    deinit {
        if outputReader == nil {
            // Never started: no reader owns the read ends.
            outputPipe.closeSubprocessHandles()
            errorPipe.closeSubprocessHandles()
        } else {
            closeOutputPipes()
        }
        inputPipe.closeSubprocessHandles()
    }

    public var processIdentifier: Int32? {
        lock.withLock { isRunning && process.isRunning ? process.processIdentifier : nil }
    }

    public func start() throws {
        process.executableURL = URL(fileURLWithPath: launch.executablePath)
        process.arguments = launch.arguments
        process.environment = launch.environment
        process.currentDirectoryURL = URL(fileURLWithPath: launch.directory, isDirectory: true)
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        // A write after the process ended gives an error, not a signal that
        // would end the app.
        _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        process.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            guard let self else { return }
            self.eventQueue.async { self.receiveExit(status) }
        }
        // The readers run before the process does, so that no output can
        // come after an early exit. They own the read ends: each closes its
        // own.
        let outputReader: PipeReader
        let errorReader: PipeReader
        do {
            outputReader = try PipeReader(handle: outputPipe.fileHandleForReading, name: "stdout") { [weak self] data in
                guard let self else { return }
                self.eventQueue.async { self.receiveOutput(data) }
            }
            errorReader = try PipeReader(handle: errorPipe.fileHandleForReading, name: "stderr") { [weak self] data in
                guard let self else { return }
                self.eventQueue.async { self.receiveErrorOutput(data) }
            }
        } catch {
            outputPipe.closeSubprocessHandles()
            errorPipe.closeSubprocessHandles()
            inputPipe.closeSubprocessHandles()
            throw error
        }
        // Before the run: a process that ends at once reports its exit on
        // another queue, and that report must find the state it clears.
        lock.withLock {
            self.outputReader = outputReader
            self.errorReader = errorReader
            isRunning = true
        }
        outputReader.start()
        errorReader.start()
        do {
            try process.run()
        } catch {
            lock.withLock { isRunning = false }
            closeOutputPipes()
            try? outputPipe.fileHandleForWriting.close()
            try? errorPipe.fileHandleForWriting.close()
            inputPipe.closeSubprocessHandles()
            throw error
        }
        // A session with no guard still works. `/bin/sh` is always there,
        // so only a system with no room for one more process gets here.
        if let orphanGuard = try? ChildProcessOrphanGuard(childProcessIdentifier: process.processIdentifier) {
            // A process that ended at once has its exit report behind it.
            let processEnded = lock.withLock {
                guard isRunning else { return true }
                self.orphanGuard = orphanGuard
                return false
            }
            if processEnded {
                orphanGuard.release()
            }
        }
    }

    /// Queues one line for the process. False when the process does not
    /// run. True means that the line is on its way, not that the process
    /// read it: the process says so itself, in its output.
    @discardableResult
    public func write(line: String) -> Bool {
        guard lock.withLock({ isRunning }) else { return false }
        let data = Data((line + "\n").utf8)
        writeQueue.async { [self] in
            // The process is gone when this fails. Its exit event says so.
            try? inputPipe.fileHandleForWriting.write(contentsOf: data)
        }
        return true
    }

    /// Ends the process: its input closes, which ends the agent (Claude Code
    /// after the work it has in hand, the Codex app-server at once), and
    /// SIGTERM follows for a process that is still there after
    /// `gracePeriod`.
    public func terminate(gracePeriod: TimeInterval = 2) {
        guard lock.withLock({ isRunning }) else { return }
        writeQueue.async { [self] in
            try? inputPipe.fileHandleForWriting.close()
        }
        eventQueue.asyncAfter(deadline: .now() + gracePeriod) { [self] in
            guard lock.withLock({ isRunning }), process.isRunning else { return }
            process.terminate()
        }
    }

    /// Ends the process now with SIGTERM, for the moment the host quits:
    /// the agent leaves its turn unfinished and exits.
    public func terminateNow() {
        guard lock.withLock({ isRunning }), process.isRunning else { return }
        process.terminate()
    }

    // MARK: - On the event queue

    private func receiveOutput(_ data: Data) {
        // The exit is the last event, also when a reader that was told to
        // stop still had data on its way.
        guard didReportExit == false else { return }
        guard data.isEmpty == false else {
            outputEnded = true
            if pendingOutput.isEmpty == false {
                emitLine(pendingOutput)
                pendingOutput.removeAll()
            }
            reportExitIfComplete()
            return
        }
        pendingOutput.append(data)
        while let newline = pendingOutput.firstIndex(of: 0x0A) {
            emitLine(pendingOutput[pendingOutput.startIndex..<newline])
            pendingOutput.removeSubrange(pendingOutput.startIndex...newline)
        }
        if pendingOutput.count > Self.lineLimit {
            pendingOutput.removeAll()
        }
    }

    private func emitLine(_ bytes: Data) {
        guard bytes.isEmpty == false, let line = String(data: bytes, encoding: .utf8) else { return }
        onEvent(.line(line))
    }

    private func receiveErrorOutput(_ data: Data) {
        guard didReportExit == false else { return }
        guard data.isEmpty == false else {
            errorEnded = true
            reportExitIfComplete()
            return
        }
        errorOutput.append(data)
        if errorOutput.count > Self.errorOutputLimit * 2 {
            errorOutput = errorOutput.suffix(Self.errorOutputLimit)
        }
    }

    private func receiveExit(_ status: Int32) {
        let orphanGuard = lock.withLock {
            isRunning = false
            defer { self.orphanGuard = nil }
            return self.orphanGuard
        }
        orphanGuard?.release()
        writeQueue.async { [self] in
            inputPipe.closeSubprocessHandles()
        }
        exitStatus = status
        reportExitIfComplete()
        // A descendant that keeps the pipes open must not hold the exit
        // back for good.
        eventQueue.asyncAfter(deadline: .now() + 1) { [self] in
            outputEnded = true
            errorEnded = true
            reportExitIfComplete()
        }
    }

    private func reportExitIfComplete() {
        guard let exitStatus, outputEnded, errorEnded, didReportExit == false else { return }
        didReportExit = true
        closeOutputPipes()
        let tail = String(decoding: errorOutput.suffix(Self.errorOutputLimit), as: UTF8.self)
        onEvent(.exited(status: exitStatus, errorOutput: tail))
    }

    /// Stops both readers. Each closes its read end itself; the write ends
    /// closed when the process started.
    private func closeOutputPipes() {
        let readers: [PipeReader?] = lock.withLock { [outputReader, errorReader] }
        readers.forEach { $0?.stop() }
    }
}

/// Reads one pipe on a thread of its own until its end, and gives each
/// chunk to `onData` in order, then an empty chunk for the end. The thread
/// is the only owner of the read end: it closes it when it ends.
///
/// No dispatch source reads the pipe: on Linux, libdispatch's epoll backend
/// can free the record of a read source while epoll still reports events
/// for it, and its manager thread then crashes
/// (swiftlang/swift-corelibs-libdispatch#949). `FileHandle.readabilityHandler`
/// is such a source.
final class PipeReader: @unchecked Sendable {
    private let handle: FileHandle
    private let name: String
    private let onData: @Sendable (Data) -> Void
    private let lock = NSLock()
    /// A pipe that only wakes the thread: `stop` writes a byte to its write
    /// end. The thread owns the read end once it runs.
    private let wakeRead: Int32
    private var wakeWrite: Int32
    private var started = false

    private static let chunkSize = 64 * 1024

    /// Owns `handle` from here on. Throws, owning nothing, when the system
    /// has no room for the wake pipe.
    init(handle: FileHandle, name: String, onData: @escaping @Sendable (Data) -> Void) throws {
        var wake: [Int32] = [-1, -1]
        guard Darwin.pipe(&wake) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        // No child process may hold the wake pipe, and a write after the
        // thread ended gives an error, not a signal that would end the app.
        _ = fcntl(wake[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(wake[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(wake[1], F_SETNOSIGPIPE, 1)
        self.handle = handle
        self.name = name
        self.onData = onData
        wakeRead = wake[0]
        wakeWrite = wake[1]
    }

    deinit {
        // A running thread holds the reader, so only a reader that never
        // started still owns its read end and the wake pipe's read end here.
        if started == false {
            try? handle.close()
            _ = Darwin.close(wakeRead)
        }
        stop()
    }

    func start() {
        lock.withLock { started = true }
        let thread = Thread { [self] in run() }
        thread.name = "toastty.agent-line-process.\(name)"
        thread.start()
    }

    /// Ends the reading before the pipe's end, as for a descendant that
    /// keeps the pipe open. The end still comes to `onData`.
    func stop() {
        let descriptor = lock.withLock {
            defer { wakeWrite = -1 }
            return wakeWrite
        }
        guard descriptor >= 0 else { return }
        // A byte, not only the close: a child that took a copy of the write
        // end would keep the hang-up from coming.
        var byte: UInt8 = 0
        _ = Darwin.write(descriptor, &byte, 1)
        _ = Darwin.close(descriptor)
    }

    private func run() {
        let descriptor = handle.fileDescriptor
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.chunkSize, alignment: 1)
        defer { buffer.deallocate() }
        var descriptors = [
            pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wakeRead, events: Int16(POLLIN), revents: 0),
        ]
        while true {
            let ready = Darwin.poll(&descriptors, nfds_t(descriptors.count), -1)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if descriptors[1].revents != 0 { break }
            guard descriptors[0].revents != 0 else { continue }
            let read = Darwin.read(descriptor, buffer, Self.chunkSize)
            if read > 0 {
                onData(Data(bytes: buffer, count: read))
            } else if read < 0, errno == EINTR || errno == EAGAIN {
                continue
            } else {
                break
            }
        }
        try? handle.close()
        _ = Darwin.close(wakeRead)
        onData(Data())
    }
}

/// Ends a child process when the app ends with no chance to end it, as at a
/// crash. Claude Code does not end at the close of its input while a turn
/// runs. Without this, it would go on with the turn with no host to answer
/// its requests, and the next launch of the app would resume the same
/// conversation in a second process. The Codex app-server ends at the close
/// of its input by itself; the guard covers a wrapper command that does not
/// pass that close on.
///
/// A small shell process waits on a pipe whose other end only the app
/// holds. The system closes that end when the app ends, in any way. The
/// shell then reads the end of the pipe and signals the child: SIGTERM, and
/// SIGKILL for a child that is still there 5 seconds later.
final class ChildProcessOrphanGuard: @unchecked Sendable {
    /// `$1` is the child's process ID. A word on the pipe before its end
    /// means that the app released the guard: the child ended.
    static let script = """
    IFS= read -r word
    [ -n "$word" ] && exit 0
    kill -TERM "$1" 2>/dev/null || exit 0
    tries=0
    while [ "$tries" -lt 50 ] && kill -0 "$1" 2>/dev/null; do sleep 0.1; tries=$((tries + 1)); done
    kill -KILL "$1" 2>/dev/null
    exit 0
    """

    private let pipe = Pipe()
    private let process = Process()
    private let lock = NSLock()
    private var isClosed = false

    init(childProcessIdentifier: Int32) throws {
        let hostEnd = pipe.fileHandleForWriting.fileDescriptor
        // No other child of the app may hold this end: the pipe would stay
        // open after the app's end. And a write to a guard that is gone
        // gives an error, not a signal that would end the app.
        _ = fcntl(hostEnd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(hostEnd, F_SETNOSIGPIPE, 1)
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", Self.script, "toastty-child-guard", String(childProcessIdentifier)]
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            pipe.closeSubprocessHandles()
            throw error
        }
        try? pipe.fileHandleForReading.close()
    }

    deinit {
        closeAsAtTheAppsEnd()
    }

    /// The child ended. The guard ends too and signals nothing: the
    /// child's process ID can belong to another process later.
    func release() {
        close(releasing: true)
    }

    /// What the system does at the app's end: it closes the app's end of
    /// the pipe with nothing written. Tests call this in place of a crash.
    func closeAsAtTheAppsEnd() {
        close(releasing: false)
    }

    private func close(releasing: Bool) {
        let wasClosed = lock.withLock {
            defer { isClosed = true }
            return isClosed
        }
        guard wasClosed == false else { return }
        if releasing {
            try? pipe.fileHandleForWriting.write(contentsOf: Data("released\n".utf8))
        }
        try? pipe.fileHandleForWriting.close()
    }
}
