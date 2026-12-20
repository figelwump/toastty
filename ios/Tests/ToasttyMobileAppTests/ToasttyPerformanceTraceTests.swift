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

    func testKeyboardTraceNamesWhoEndedTheFocusAndKeepsACopyUntilDiscard() throws {
        let center = NotificationCenter()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let trace = ToasttyPerformanceTrace(center: center, saveDirectory: directory)
        defer { trace.stop(); trace.discard() }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        let field = ToasttyComposerUIKitTextView()
        field.frame = CGRect(x: 0, y: 0, width: 200, height: 40)
        field.text = "PRIVATE-DRAFT"
        window.rootViewController?.view.addSubview(field)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        XCTAssertTrue(field.becomeFirstResponder())

        trace.start(.keyboard)
        trace.record(.frame)
        trace.record(.chatBody)
        trace.record(.chatAppend)
        center.post(name: UIResponder.keyboardWillHideNotification, object: nil)
        dropFocusLikeAnotherCaller(field, trace: trace)
        center.post(name: UIResponder.keyboardDidHideNotification, object: nil)
        center.post(name: UIWindow.didResignKeyNotification, object: window)
        trace.stop()

        guard case .finished(let snapshot) = trace.state else { return XCTFail("Still recording") }
        XCTAssertEqual(snapshot.kind, .keyboard)
        XCTAssertEqual(snapshot.entries.map(\.event),
                       [.chatAppend, .keyboardWillHide, .resignRequested, .keyboardDidHide, .windowResignedKey])
        // The field still had the focus when the keyboard started to hide.
        XCTAssertEqual(snapshot.entries[1].detail, "ToasttyComposerUIKitTextView")
        XCTAssertNotEqual(snapshot.entries[3].detail, "ToasttyComposerUIKitTextView")
        XCTAssertEqual(snapshot.entries[4].detail, "UIWindow")
        let resign = try XCTUnwrap(snapshot.entries[2].stack)
        XCTAssertTrue(resign.contains { $0.symbol?.contains("dropFocusLikeAnotherCaller") == true },
                      resign.compactMap(\.symbol).joined(separator: "\n"))
        XCTAssertTrue(resign.allSatisfy { $0.image.contains("/") == false })

        let saved = try XCTUnwrap(trace.savedFile)
        XCTAssertEqual(saved.deletingLastPathComponent().standardizedFileURL, directory.standardizedFileURL)
        let json = try String(contentsOf: saved, encoding: .utf8)
        XCTAssertFalse(json.contains("PRIVATE"))
        XCTAssertTrue(json.contains(#""kind":"keyboard""#))
        trace.discard()
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
    }

    func testKeyboardCloseCountIgnoresUIKitsRepeatedHideNotifications() {
        let center = NotificationCenter()
        let trace = ToasttyPerformanceTrace(center: center, saveDirectory: FileManager.default.temporaryDirectory)
        defer { trace.stop(); trace.discard() }
        trace.start(.keyboard)
        // Up when the trace starts, then a drag's two hides, then one more close.
        for name in [UIResponder.keyboardDidHideNotification, UIResponder.keyboardDidHideNotification,
                     UIResponder.keyboardDidShowNotification, UIResponder.keyboardDidHideNotification,
                     UIResponder.keyboardDidHideNotification] {
            center.post(name: name, object: nil)
        }
        trace.stop()
        guard case .finished(let snapshot) = trace.state else { return XCTFail("Still recording") }
        XCTAssertEqual(snapshot.keyboardCloseCount, 2)
    }

    /// A named caller, so the recorded stack must show this function. The
    /// field's own override reports to the shared trace.
    @inline(never)
    private func dropFocusLikeAnotherCaller(_ field: UITextView, trace: ToasttyPerformanceTrace) {
        trace.record(.resignRequested, field: field, stack: true)
        XCTAssertTrue(field.resignFirstResponder())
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
