import Foundation

extension Pipe {
    /// A subprocess takes one end when it launches, but the parent still
    /// owns the other. On Linux, releasing a Pipe does not close its handles.
    /// Explicitly close both to cover a failed launch as well.
    public func closeSubprocessHandles() {
        try? fileHandleForReading.close()
        try? fileHandleForWriting.close()
    }
}
