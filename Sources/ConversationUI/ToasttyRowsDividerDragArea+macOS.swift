#if os(macOS)
import AppKit
import SwiftUI

/// Takes the pointer's drags and double-clicks on the divider of the waiting
/// cards, and shows the resize cursor. On macOS 26, a SwiftUI drag gesture on
/// the divider gets no events.
struct ToasttyRowsDividerDragArea: NSViewRepresentable {
    /// How far the pointer is above its start, and whether the drag ended.
    let drag: @MainActor (_ distance: CGFloat, _ ends: Bool) -> Void
    let doubleClick: @MainActor () -> Void
    let hover: @MainActor (Bool) -> Void

    func makeNSView(context _: Context) -> Area { Area() }

    func updateNSView(_ view: Area, context _: Context) {
        view.drag = drag
        view.doubleClick = doubleClick
        view.hover = hover
    }

    final class Area: NSView {
        var drag: (@MainActor (CGFloat, Bool) -> Void)?
        var doubleClick: (@MainActor () -> Void)?
        var hover: (@MainActor (Bool) -> Void)?
        private var start: CGFloat?
        private var isDragging = false

        override var mouseDownCanMoveWindow: Bool { false }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
            addTrackingArea(NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeInActiveApp, .inVisibleRect], owner: self
            ))
        }

        override func mouseEntered(with _: NSEvent) { hover?(true) }
        override func mouseExited(with _: NSEvent) { hover?(false) }
        override func cursorUpdate(with _: NSEvent) { NSCursor.resizeUpDown.set() }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeUpDown)
        }

        override func mouseDown(with event: NSEvent) {
            isDragging = false
            start = event.clickCount == 2 ? nil : event.locationInWindow.y
            if start == nil { doubleClick?() }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            let distance = event.locationInWindow.y - start
            // A click with a small movement is no drag.
            guard isDragging || abs(distance) >= 2 else { return }
            isDragging = true
            drag?(distance, false)
        }

        override func mouseUp(with event: NSEvent) {
            if let start, isDragging { drag?(event.locationInWindow.y - start, true) }
            start = nil
            isDragging = false
        }
    }
}
#endif
