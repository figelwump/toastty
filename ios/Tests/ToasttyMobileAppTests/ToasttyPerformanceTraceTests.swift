#if DEBUG
import SwiftUI
import UIKit
import XCTest
@testable import ToasttyMobileApp

@MainActor
final class ToasttyPerformanceTraceTests: XCTestCase {
    func testOnlyRequestedWindowIsExportedAndFieldsAreAnonymous() throws {
        let trace = ToasttyPerformanceTrace.shared
        defer {
            trace.stop()
            trace.discard()
        }
        let coordinator = ToasttyComposerTextView(
            text: "", onTextChange: { _, _ in }, isFocused: .constant(false),
            placeholder: "Message", isEnabled: true, accessibilityLabel: "Message", accessibilityHint: ""
        ).makeCoordinator()
        let field = ToasttyComposerUIKitTextView()
        field.accessibilityLabel = "PRIVATE-TITLE"
        field.accessibilityIdentifier = "PRIVATE-ID"
        trace.record(.chatAppend)
        trace.start()
        coordinator.textViewDidBeginEditing(field)
        trace.start()
        field.text = "PRIVATE-DRAFT"
        coordinator.textViewDidChange(field)
        coordinator.textViewDidChangeSelection(field)
        coordinator.textViewDidEndEditing(field)
        coordinator.textViewDidBeginEditing(ToasttyComposerUIKitTextView())
        trace.stop()
        trace.record(.sessionListChanged)
        trace.start()
        guard case .finished(let snapshot) = trace.state else { return XCTFail("Lost completed trace") }
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("PRIVATE"))
        XCTAssertEqual(snapshot.entries.map(\.event), [.focusBegan, .focusEnded, .focusBegan])
        XCTAssertEqual(snapshot.entries.map(\.fieldNumber), [1, 1, 2])
        XCTAssertFalse(snapshot.appBuild.isEmpty)
        XCTAssertNotNil(snapshot.entries.last?.mainThreadCPUMs)
        XCTAssertEqual(snapshot.entries.map(\.elapsedMs), snapshot.entries.map(\.elapsedMs).sorted())
        trace.discard()
        trace.start()
        trace.record(.focusEnded, field: field)
        trace.stop()
        guard case .finished(let next) = trace.state else { return XCTFail("No second trace") }
        XCTAssertEqual(next.entries.map(\.event), [.focusEnded])
        XCTAssertEqual(next.entries.first?.fieldNumber, 1)
    }

    func testTimerEndsRecordingWithoutUserAction() async throws {
        let trace = ToasttyPerformanceTrace(duration: 0.1)
        defer { trace.stop() }
        trace.start()
        try await Task.sleep(for: .milliseconds(400))
        guard case .finished(let snapshot) = trace.state else { return XCTFail("Still recording") }
        XCTAssertEqual(snapshot.reason, .timeout)
        XCTAssertGreaterThanOrEqual(snapshot.durationMs, 90)
    }

    func testKeyboardEventsStopAtBackgroundAndObserversDoNotAccumulate() {
        let center = NotificationCenter()
        let trace = ToasttyPerformanceTrace(center: center)
        defer { trace.stop() }
        for _ in 0..<2 {
            trace.start()
            center.post(name: UIResponder.keyboardWillHideNotification, object: nil)
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            guard case .finished(let snapshot) = trace.state else { return XCTFail("Still recording") }
            XCTAssertEqual(snapshot.entries.map(\.event), [.keyboardWillHide])
            XCTAssertEqual(snapshot.reason, .background)
            trace.discard()
        }
    }
}
#endif
