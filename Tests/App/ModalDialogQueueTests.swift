@testable import ToasttyApp
import AppKit
import XCTest

/// Each queued item stands in for a dialog: it runs the main run loop in the
/// modal panel mode, as `runModal()` does, without showing a window.
@MainActor
final class ModalDialogQueueTests: XCTestCase {
    @MainActor
    private final class Events {
        var items: [String] = []
        var mainActorJobRan = false
        var secondAsked = false
    }

    /// Runs the run loop in the modal panel mode until `done` holds or two
    /// seconds pass, and returns whether `done` holds.
    private static func runModalLoop(until done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while done() == false, Date() < deadline {
            RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.05))
        }
        return done()
    }

    /// A modal run loop inside a main-queue job runs no other main-actor
    /// job, which stopped the socket while an alert showed.
    func testMainActorWorkRunsWhileADialogShows() async {
        let events = Events()
        let answer = await ModalDialogQueue.run { () -> Bool in
            Task { @MainActor in events.mainActorJobRan = true }
            return Self.runModalLoop { events.mainActorJobRan }
        }
        XCTAssertTrue(answer, "a main-actor job did not run while the dialog showed")
    }

    func testADialogThatComesWhileAnotherShowsWaitsForIt() async {
        let events = Events()
        await ModalDialogQueue.run {
            events.items.append("first opens")
            Task { @MainActor in
                ModalDialogQueue.perform { events.items.append("second opens") }
                events.secondAsked = true
            }
            XCTAssertTrue(Self.runModalLoop { events.secondAsked })
            // Gives a second dialog that would stack the time to open.
            RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.1))
            events.items.append("first closes")
        }
        // Queued after the second, so it returns once the second has run.
        await ModalDialogQueue.run {}
        XCTAssertEqual(events.items, ["first opens", "first closes", "second opens"])
    }
}
