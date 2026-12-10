import AppKit
import CoreFoundation
import Foundation

/// Starts Toastty's app-modal dialogs from a run-loop block, one at a time.
///
/// A modal run loop (`NSAlert.runModal()`, `NSSavePanel.runModal()`) that
/// starts inside a main-queue job, such as a main-actor task, runs no other
/// main-queue job until it ends: the automation socket, a paired phone and a
/// direct session stop until the user answers. A run-loop block is not a
/// main-queue job, so a modal run loop that starts in one keeps main-actor
/// work running.
///
/// The dialogs wait for each other. A dialog that comes while another one
/// shows opens after that one closes, in order, so two never stack. That
/// includes an app-modal dialog that the queue did not start, such as one
/// that a menu item runs.
///
/// Code that reaches a dialog from a main-queue job uses one of these:
/// - `show(_:)` for an alert whose only button is OK.
/// - `run(_:)` from async code that needs the user's answer: the task waits
///   for the answer without holding the main queue.
/// - `perform(_:)` from synchronous code that can ask and needs the answer
///   at once, such as a close that asks first. The code runs in its turn.
/// - `performWithoutWaiting(_:)` from such code that must not wait for a
///   dialog that shows.
/// A dialog that a menu, a button or a key starts at once, inside the event,
/// does not need the queue: event handling is not a main-queue job.
@MainActor
enum ModalDialogQueue {
    /// The work that waits for its turn, oldest first.
    private static var waiting: [@MainActor () -> Void] = []
    /// Whether `runWaiting` runs, so a new item waits for it.
    private static var isRunning = false

    /// Shows `alert` in its turn, and returns at once.
    static func show(_ alert: NSAlert) {
        perform { _ = alert.runModal() }
    }

    /// Runs `dialog`, which shows a dialog and returns the user's answer, in
    /// its turn, and returns that answer.
    static func run<Answer: Sendable>(_ dialog: @escaping @MainActor () -> Answer) async -> Answer {
        await withCheckedContinuation { continuation in
            perform { continuation.resume(returning: dialog()) }
        }
    }

    /// Runs `work`, code that can show a dialog, in its turn: in a run-loop
    /// block, after the dialogs and work that came before it.
    static func perform(_ work: @escaping @MainActor () -> Void) {
        waiting.append(work)
        guard isRunning == false else { return }
        isRunning = true
        startInRunLoopBlock { runWaiting() }
    }

    /// Runs `work` in a run-loop block at once, without waiting for a dialog
    /// that shows, for work that most often asks nothing and must not wait,
    /// such as a terminal close. A dialog that it shows opens over a dialog
    /// that shows; queued dialogs wait for it.
    static func performWithoutWaiting(_ work: @escaping @MainActor () -> Void) {
        startInRunLoopBlock(work)
    }

    private static func startInRunLoopBlock(_ work: @escaping @MainActor () -> Void) {
        #if os(Linux)
        // GTK pumps Foundation's run loop. Headless async tests instead
        // drive the main actor through libdispatch without a run-loop pump.
        if LinuxMainLoopIntegration.mainQueueFileDescriptor == nil {
            Task { @MainActor in work() }
            return
        }
        #endif
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { work() }
        }
        // A block runs at the run loop's next pass, which can wait for the
        // next event when the loop is about to sleep.
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private static func runWaiting() {
        while waiting.isEmpty == false {
            #if !os(Linux)
            // Another app-modal dialog shows, and its modal run loop runs
            // this block. AppKit posts no notice when it closes, so look again
            // a moment later.
            guard NSApp.modalWindow == nil else {
                let timer = Timer(timeInterval: 0.2, repeats: false) { _ in
                    MainActor.assumeIsolated { runWaiting() }
                }
                RunLoop.main.add(timer, forMode: .common)
                return
            }
            #endif
            waiting.removeFirst()()
        }
        isRunning = false
    }
}
