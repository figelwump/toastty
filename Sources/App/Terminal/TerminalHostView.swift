import AppKit
import Carbon.HIToolbox
import Foundation
import QuartzCore
#if TOASTTY_HAS_GHOSTTY_KIT
import CoreState
import GhosttyKit
#endif

private extension NSView {
    var hasHiddenAncestor: Bool {
        var ancestor = superview
        while let current = ancestor {
            if current.isHidden {
                return true
            }
            ancestor = current.superview
        }
        return false
    }
}

/// What a terminal's view did with one key press. It names the key only by
/// its code and flags; a record made from it must not name typed characters.
struct TerminalKeyPress {
    let keyCode: UInt16
    let modifierFlags: NSEvent.ModifierFlags
    let isRepeat: Bool
    /// How the press counts for the protection of a draft in an agent's prompt.
    let localInputKind: TerminalLocalInputKind
    /// The view held unfinished composed text when the key came.
    let hadComposedText: Bool
    /// The press went to Ghostty as a part of composing. Ghostty then sends
    /// no arrow key, Return or Escape to the program.
    var composing = false
    /// The modifiers that went to Ghostty with the key, as `ghostty_input_mods_e`.
    /// `nil` when the view had no surface, so the key went nowhere.
    var ghosttyModifiers: UInt32?
    /// The press went to Ghostty with text, not only as a key code.
    var sentText = false
    var ghosttyHandled: Bool?
}

final class TerminalHostView: NSView {
    var activatePanelIfNeeded: (() -> Bool)?
    var openCommandClickLink: ((URL, Bool) -> Bool)?
    var resolveFileDrop: (([URL]) -> PreparedFileDrop?)?
    var performFileDrop: ((PreparedFileDrop) -> Bool)?
    var openSearchSelectionURL: ((URL) -> Bool)?
    /// Opens the quick entry panel with the selected text attached.
    var newTaskFromSelection: ((String) -> Void)?
    /// Gives the owning controller a chance to reclaim AppKit first responder
    /// when the host view finishes attaching or becomes visible again.
    var requestFirstResponderIfNeeded: (() -> Void)?
    var handleLocalInterruptKey: ((TerminalLocalInterruptKind) -> Void)?
    /// Fired for any local keyboard or paste input so remote-access can
    /// invalidate an open remote-send epoch. Must stay O(1): the owning
    /// controller forwards a bare panel identity, no per-keystroke work here.
    var handleLocalInput: ((TerminalLocalInputKind) -> Void)?
    /// Says what this view did with a key press, for an owner that keeps a
    /// record of one terminal's keys. Must stay cheap: it runs for each key.
    var reportKeyPress: ((TerminalKeyPress) -> Void)?
    private var pendingFileDrop: PreparedFileDrop?
    private var pendingVisibilitySyncGeneration = 0
    private var mouseTrackingArea: NSTrackingArea?
    private weak var observedWindow: NSWindow?
    private var windowOcclusionObserver: NSObjectProtocol?
    private var lastKnownSurfaceVisibility: Bool?
    private var isPresented: Bool?
    private var trackedPressedModifierKeyCodes: [UInt16] = []
    private var markedText = NSMutableAttributedString(string: "")
    private var keyTextAccumulator: [String]?
    private var pendingCommandClickLinkOpen: PendingCommandClickLinkOpen?
    private(set) var isEffectivelyVisible = false
    var applicationIsActiveProvider: () -> Bool = { NSApp.isActive }

    private struct PendingCommandClickLinkOpen {
        var url: URL
        var usesAlternatePlacement: Bool
        var initialEventWindowLocation: NSPoint
    }

    private static let fileURLReadOptions: [NSPasteboard.ReadingOptionKey: Any] = [
        .urlReadingFileURLsOnly: true,
    ]
    private static let searchWithGoogleMenuItemTitle = "Search with Google"
    static let newTaskFromSelectionMenuItemTitle = "New Task from Selection…"
    private static let commandClickDragCancellationDistance: CGFloat = 4

    #if TOASTTY_HAS_GHOSTTY_KIT
    private var ghosttySurface: ghostty_surface_t?
    var ghosttySurfaceHooks = GhosttySurfaceHooks.live
    /// Tracks the last focus value sent to Ghostty to avoid redundant calls.
    /// Each `ghostty_surface_set_focus` call restarts the internal cursor blink
    /// timer; calling it on every layout pass causes irregular blinking and
    /// input jitter. `nil` means the live surface's current focus is unknown,
    /// which can happen when a reused surface is remounted into a new host.
    private var lastAppliedSurfaceFocus: Bool?
    private var rightMousePressWasForwarded = false
    private var ghosttyMouseCursorStyle: GhosttyMouseCursorStyle = .horizontalText
    private var ghosttyMouseCursorVisible = true

    private struct ForwardedMousePress {
        let surface: ghostty_surface_t
        let button: ghostty_input_mouse_button_e
        let x: Double
        let y: Double
        let mods: ghostty_input_mods_e
        var forwardsSuppressedMouseUpToSuper: Bool
    }

    private struct SuppressedMouseRelease {
        let forwardToSuper: Bool
    }

    private struct GhosttyMouseSnapshot {
        let x: Double
        let y: Double
        let mods: ghostty_input_mods_e
    }

    private var forwardedMousePresses: [UInt32: ForwardedMousePress] = [:]
    private var suppressedMouseReleaseButtons: [UInt32: SuppressedMouseRelease] = [:]
    private var suppressFocusTransferLeftMouseSequence = false

    struct VisibilityTraceSnapshot: Equatable {
        let hasWindow: Bool
        let isHidden: Bool
        let hasHiddenAncestor: Bool
        let windowVisible: Bool
        let selfAlphaThousandths: Int
        let minAncestorAlphaThousandths: Int
        let minChainAlphaThousandths: Int

        var logicallyVisibleIgnoringTransparency: Bool {
            hasWindow && isHidden == false && hasHiddenAncestor == false && windowVisible
        }

        var visuallyTransparent: Bool {
            minChainAlphaThousandths <= 10
        }

        var resolvedVisible: Bool {
            logicallyVisibleIgnoringTransparency && visuallyTransparent == false
        }
    }
    private var ghosttyMouseOverLinkURL: String?
    #if DEBUG
    var hoveredGhosttyLinkURLForTesting: String? {
        ghosttyMouseOverLinkURL
    }
    #endif
    // Ghostty can briefly report no hovered link while a flagsChanged-driven
    // hover refresh is re-evaluating a stationary pointer. Keep a tiny
    // suppression window so Cmd-hover link opens survive transient nil clears.
    private var syntheticLinkHoverRefreshSuppressionCount = 0
    // Shift flagsChanged events we deliberately withheld from Ghostty while the
    // pointer is Cmd-hovering a link. Ghostty re-evaluates its own link
    // underline from tracked modifier state on each flagsChanged, and a shift
    // press there clears the underline even though the cached URL stays armed.
    // Tracking suppressed presses lets us silently swallow the matching
    // release so Ghostty's modifier view stays consistent.
    private var suppressedShiftFlagsChangedKeyCodes: Set<UInt16> = []
    #endif

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        syncLayerContentsScale()
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool {
        true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        _ = event
        return true
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        #if TOASTTY_HAS_GHOSTTY_KIT
        if result {
            synchronizeGhosttySurfaceFocusFromApplicationState()
        }
        #endif
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        #if TOASTTY_HAS_GHOSTTY_KIT
        if result {
            discardUnfinishedComposition()
            syncSurfaceFocus(
                false,
                reason: "resign_first_responder"
            )
        }
        #endif
        return result
    }

    #if TOASTTY_HAS_GHOSTTY_KIT
    /// Ends a composed character that the person did not finish, such as a
    /// dead key or an input method's candidate. AppKit does not end it when
    /// the keyboard goes to another view. While it stays, Ghostty takes
    /// every arrow key, Return and Escape for a part of the composing and
    /// sends none of them to the program: the terminal looks dead when the
    /// keyboard comes back.
    private func discardUnfinishedComposition() {
        guard markedText.length > 0 else { return }
        inputContext?.discardMarkedText()
        unmarkText()
        ToasttyLog.info("Ended unfinished composed text in a terminal that lost the keyboard", category: .input)
    }
    #endif

    // AppKit sends these callbacks for ancestor visibility changes as well.
    override func viewDidHide() {
        super.viewDidHide()
        #if TOASTTY_HAS_GHOSTTY_KIT
        syncSurfaceVisibility(reason: "view_hidden")
        #else
        isEffectivelyVisible = window != nil && isHidden == false && hasHiddenAncestor == false
        #endif
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        #if TOASTTY_HAS_GHOSTTY_KIT
        syncSurfaceVisibility(reason: "view_revealed")
        #else
        isEffectivelyVisible = window != nil && isHidden == false && hasHiddenAncestor == false
        #endif
    }

    deinit {
        #if TOASTTY_HAS_GHOSTTY_KIT
        // Keep the deinitializer synchronous. The back-deployed @MainActor
        // deinit path has crashed during XCTest host teardown on macOS.
        MainActor.assumeIsolated {
            invalidatePendingVisibilitySync()
            if let windowOcclusionObserver {
                NotificationCenter.default.removeObserver(windowOcclusionObserver)
            }
        }
        #endif
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        #if TOASTTY_HAS_GHOSTTY_KIT
        syncSurfaceVisibility(reason: "superview_changed")
        syncGhosttyCursorOwner()
        #else
        isEffectivelyVisible = window != nil && isHidden == false && hasHiddenAncestor == false
        #endif
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        #if TOASTTY_HAS_GHOSTTY_KIT
        updateWindowOcclusionObservation()
        syncLayerContentsScale()
        syncSurfaceVisibility(reason: "window_changed")
        syncGhosttyCursorOwner()
        #else
        syncLayerContentsScale()
        isEffectivelyVisible = window != nil && isHidden == false && hasHiddenAncestor == false
        #endif
        requestFirstResponderIfNeeded?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncLayerContentsScale()
    }

    override func updateTrackingAreas() {
        if let mouseTrackingArea {
            removeTrackingArea(mouseTrackingArea)
        }

        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [
                .mouseEnteredAndExited,
                .mouseMoved,
                .inVisibleRect,
                .activeAlways,
            ],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        mouseTrackingArea = trackingArea
        super.updateTrackingAreas()
    }

    #if TOASTTY_HAS_GHOSTTY_KIT
    func setGhosttySurface(_ surface: ghostty_surface_t?) {
        // SwiftUI re-renders panel chrome when terminal metadata changes.
        // Reapplying the exact same live surface here would clear the cached
        // focus/occlusion state and replay visibility restoration on the active
        // terminal, which shows up as cursor jitter in TUIs like Claude Code.
        guard ghosttySurface != surface else {
            return
        }

        // If a live surface is being replaced while mouse or modifier input is
        // in flight, release it against the old surface before switching
        // pointers so Ghostty does not retain dirty per-surface state.
        _ = releaseForwardedMousePressesIfNeeded(reason: "surface_replacement")
        _ = drainTrackedGhosttyModifiers(reason: "surface_replacement")
        ghosttySurface = surface
        lastAppliedSurfaceFocus = nil
        rightMousePressWasForwarded = false
        suppressFocusTransferLeftMouseSequence = false
        pendingFileDrop = nil
        lastKnownSurfaceVisibility = nil
        trackedPressedModifierKeyCodes.removeAll()
        ghosttyMouseCursorStyle = .horizontalText
        ghosttyMouseCursorVisible = true
        ghosttyMouseOverLinkURL = nil
        syntheticLinkHoverRefreshSuppressionCount = 0
        suppressedShiftFlagsChangedKeyCodes.removeAll()
        syncGhosttyCursorOwner()
        syncSurfaceVisibility(reason: "surface_assignment")
    }

    /// Updates Ghostty surface focus only when the value actually changes.
    /// Returns `true` if focus was applied (i.e. it changed), `false` if
    /// it was a no-op.
    @discardableResult
    func syncSurfaceFocus(
        _ focused: Bool,
        reason: String
    ) -> Bool {
        if focused == false {
            suppressFocusTransferLeftMouseSequence = false
            _ = releaseForwardedMousePressesIfNeeded(reason: reason)
        }
        guard let ghosttySurface else {
            lastAppliedSurfaceFocus = nil
            return false
        }
        guard lastAppliedSurfaceFocus != focused else {
            return false
        }
        lastAppliedSurfaceFocus = focused
        ghosttySurfaceHooks.setFocus(ghosttySurface, focused)
        return true
    }

    private func updateWindowOcclusionObservation() {
        guard observedWindow !== window else {
            return
        }

        stopObservingWindowOcclusion()
        observedWindow = window

        guard let window else {
            return
        }

        windowOcclusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncSurfaceVisibility(reason: "window_occlusion_changed")
            }
        }
    }

    private func stopObservingWindowOcclusion() {
        if let windowOcclusionObserver {
            NotificationCenter.default.removeObserver(windowOcclusionObserver)
        }
        windowOcclusionObserver = nil
        observedWindow = nil
    }

    func resolvedGhosttySurfaceFocusState() -> Bool {
        isEffectivelyVisible &&
            applicationIsActiveProvider() &&
            window?.isKeyWindow == true &&
            window?.firstResponder === self
    }

    @discardableResult
    func synchronizeGhosttySurfaceFocusFromApplicationState() -> Bool {
        let focused = resolvedGhosttySurfaceFocusState()
        syncSurfaceFocus(
            focused,
            reason: "application_state"
        )
        return focused
    }

    func setGhosttyMouseShape(_ shape: ghostty_action_mouse_shape_e) {
        assert(Thread.isMainThread)
        guard let nextCursorStyle = Self.ghosttyMouseCursorStyle(for: shape),
              nextCursorStyle != ghosttyMouseCursorStyle else {
            return
        }
        ghosttyMouseCursorStyle = nextCursorStyle
        syncGhosttyCursorOwner()
    }

    private func resolvedSurfaceVisibility(includeTransparentAncestors: Bool) -> Bool {
        guard isPresented != false, let window else {
            return false
        }
        guard isHidden == false, hasHiddenAncestor == false else {
            return false
        }
        // The mounted SwiftUI tree can still have its previous opacity during a
        // switch. Once it declares visibility, use that instead of its alpha.
        if isPresented == nil, includeTransparentAncestors, alphaChainIsEffectivelyTransparent {
            return false
        }
        return window.occlusionState.contains(.visible)
    }

    func setPresented(_ presented: Bool?) {
        guard isPresented != presented else { return }
        isPresented = presented
        syncSurfaceVisibility(reason: "presentation_changed")
    }

    @discardableResult
    func synchronizePresentationVisibility(reason: String) -> Bool {
        syncSurfaceVisibility(
            reason: reason,
            includeTransparentAncestors: true
        )
        return isEffectivelyVisible
    }

    private func syncSurfaceVisibility(
        reason: String,
        includeTransparentAncestors: Bool = false
    ) {
        let visible = resolvedSurfaceVisibility(
            includeTransparentAncestors: includeTransparentAncestors
        )
        if shouldDeferInvisibleVisibilityUpdate(visible: visible) {
            scheduleDeferredVisibilitySync()
            return
        }

        invalidatePendingVisibilitySync()
        applySurfaceVisibility(visible: visible, reason: reason)
    }

    private func shouldDeferInvisibleVisibilityUpdate(visible: Bool) -> Bool {
        guard visible == false else {
            return false
        }
        guard window == nil,
              isHidden == false,
              hasHiddenAncestor == false,
              lastKnownSurfaceVisibility == true else {
            return false
        }
        return true
    }

    private func scheduleDeferredVisibilitySync() {
        invalidatePendingVisibilitySync()
        let generation = pendingVisibilitySyncGeneration
        // Use a generation token instead of storing a Swift Task so teardown
        // does not have to destroy task-local state from NSView deallocation.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.pendingVisibilitySyncGeneration == generation else { return }
            self.invalidatePendingVisibilitySync()
            self.applySurfaceVisibility(
                visible: self.resolvedSurfaceVisibility(includeTransparentAncestors: false),
                reason: "deferred_window_reattach_check"
            )
        }
    }

    private func invalidatePendingVisibilitySync() {
        pendingVisibilitySyncGeneration &+= 1
    }

    private var alphaChainIsEffectivelyTransparent: Bool {
        min(Self.alphaThousandths(alphaValue), minimumAncestorAlphaThousandths()) <= 10
    }

    private func minimumAncestorAlphaThousandths() -> Int {
        var result = 1_000
        var ancestor = superview
        while let current = ancestor {
            result = min(result, Self.alphaThousandths(current.alphaValue))
            ancestor = current.superview
        }
        return result
    }

    private static func alphaThousandths(_ alpha: CGFloat) -> Int {
        Int((max(0, min(1, alpha)) * 1_000).rounded())
    }

    func visibilityTraceSnapshot() -> VisibilityTraceSnapshot {
        let hasWindow = window != nil
        let windowVisible = window?.occlusionState.contains(.visible) == true
        let selfAlphaThousandths = Self.alphaThousandths(alphaValue)
        let minAncestorAlphaThousandths = minimumAncestorAlphaThousandths()
        let minChainAlphaThousandths = min(selfAlphaThousandths, minAncestorAlphaThousandths)
        return VisibilityTraceSnapshot(
            hasWindow: hasWindow,
            isHidden: isHidden,
            hasHiddenAncestor: hasHiddenAncestor,
            windowVisible: windowVisible,
            selfAlphaThousandths: selfAlphaThousandths,
            minAncestorAlphaThousandths: minAncestorAlphaThousandths,
            minChainAlphaThousandths: minChainAlphaThousandths
        )
    }

    private func applySurfaceVisibility(visible: Bool, reason: String) {
        isEffectivelyVisible = visible
        syncGhosttyCursorOwner()
        if visible {
            requestFirstResponderIfNeeded?()
        } else {
            suppressFocusTransferLeftMouseSequence = false
            _ = releaseForwardedMousePressesIfNeeded(reason: reason)
        }

        guard let ghosttySurface else {
            lastKnownSurfaceVisibility = nil
            return
        }
        guard lastKnownSurfaceVisibility != visible else {
            return
        }

        lastKnownSurfaceVisibility = visible
        if let layer {
            // Ghostty's AppKit layer can request a synchronous draw on a
            // bounds change even while the renderer is occluded. Stop those
            // requests and drop the displayed frame without unmounting the PTY.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.isHidden = !visible
            layer.needsDisplayOnBoundsChange = visible
            if !visible { layer.contents = nil }
            CATransaction.commit()
        }
        ghosttySurfaceHooks.setOcclusion(ghosttySurface, visible)
        if visible {
            let shouldRestoreFocus = applicationIsActiveProvider() &&
                window?.isKeyWindow == true &&
                window?.firstResponder === self
            syncSurfaceFocus(
                shouldRestoreFocus,
                reason: "visibility_restoration"
            )
            GhosttyRuntimeManager.shared.requestImmediateTick()
            ghosttySurfaceHooks.refresh(ghosttySurface)
        } else {
            syncSurfaceFocus(
                false,
                reason: "visibility_hidden"
            )
        }
        ToasttyLog.debug(
            "Updated Ghostty surface occlusion",
            category: .ghostty,
            metadata: [
                "visible": visible ? "true" : "false",
                "reason": reason,
                "restored_focus": visible &&
                    applicationIsActiveProvider() &&
                    window?.isKeyWindow == true &&
                    window?.firstResponder === self ? "true" : "false",
                "has_window": window == nil ? "false" : "true",
                "is_hidden": isHidden ? "true" : "false",
                "has_hidden_ancestor": hasHiddenAncestor ? "true" : "false",
            ]
        )
    }

    func setGhosttyMouseVisibility(_ visibility: ghostty_action_mouse_visibility_e) {
        assert(Thread.isMainThread)
        let nextVisible: Bool
        switch visibility {
        case GHOSTTY_MOUSE_VISIBLE:
            nextVisible = true
        case GHOSTTY_MOUSE_HIDDEN:
            nextVisible = false
        default:
            return
        }
        guard nextVisible != ghosttyMouseCursorVisible else {
            return
        }
        ghosttyMouseCursorVisible = nextVisible
        syncGhosttyCursorOwner()
    }

    func setGhosttyMouseOverLink(_ url: String?, rawByteLength: Int? = nil) {
        assert(Thread.isMainThread)
        let normalizedURL = url?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextURL = normalizedURL?.isEmpty == false ? normalizedURL : nil
        if nextURL == nil,
           ghosttyMouseOverLinkURL != nil,
           syntheticLinkHoverRefreshSuppressionCount > 0 {
            ToasttyLog.debug(
                "Suppressed Ghostty hovered-link clear during synthetic refresh",
                category: .ghostty,
                metadata: [
                    "raw_byte_length": rawByteLength.map(String.init) ?? "unknown",
                    "incoming_url": url ?? "nil",
                    "previous_url": ghosttyMouseOverLinkURL ?? "nil",
                ]
            )
            return
        }
        guard nextURL != ghosttyMouseOverLinkURL else {
            return
        }
        ToasttyLog.debug(
            "Updated Ghostty hovered-link state",
            category: .ghostty,
            metadata: [
                "raw_byte_length": rawByteLength.map(String.init) ?? "unknown",
                "incoming_url": url ?? "nil",
                "normalized_url": nextURL ?? "nil",
                "previous_url": ghosttyMouseOverLinkURL ?? "nil",
                "trimmed": normalizedURL != url ? "true" : "false",
            ]
        )
        ghosttyMouseOverLinkURL = nextURL
        syncGhosttyCursorOwner()
    }

    func syncGhosttyCursorOwner() {
        guard let terminalSurfaceScrollView = enclosingScrollView as? TerminalSurfaceScrollView else {
            return
        }
        let ownsCursor = resolvedSurfaceVisibility(includeTransparentAncestors: true)
        terminalSurfaceScrollView.applyGhosttyCursor(
            style: ownsCursor ? effectiveGhosttyMouseCursorStyle() : nil,
            visible: ownsCursor ? ghosttyMouseCursorVisible : true
        )
    }

    private func effectiveGhosttyMouseCursorStyle() -> GhosttyMouseCursorStyle {
        if ghosttyMouseOverLinkURL != nil {
            return .link
        }
        return ghosttyMouseCursorStyle
    }

    func setGhosttyScrollbar(
        totalRows: Int,
        offsetRows: Int,
        visibleRows: Int
    ) {
        assert(Thread.isMainThread)
        guard let terminalSurfaceScrollView = enclosingScrollView as? TerminalSurfaceScrollView else {
            return
        }
        terminalSurfaceScrollView.applyScrollbar(
            totalRows: totalRows,
            offsetRows: offsetRows,
            visibleRows: visibleRows
        )
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let fileURLs = Self.fileURLs(from: sender.draggingPasteboard)
        guard fileURLs.isEmpty == false else {
            pendingFileDrop = nil
            return []
        }
        guard let preparedDrop = resolveFileDrop?(fileURLs) else {
            pendingFileDrop = nil
            return []
        }
        pendingFileDrop = preparedDrop
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        pendingFileDrop != nil
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let pendingFileDrop else {
            return false
        }
        self.pendingFileDrop = nil

        focusHostViewIfNeeded()
        return performFileDrop?(pendingFileDrop) ?? false
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        pendingFileDrop = nil
        super.draggingExited(sender)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        pendingFileDrop = nil
        super.concludeDragOperation(sender)
    }

    override func mouseDown(with event: NSEvent) {
        let firstResponderBefore = window?.firstResponder
        let wasFirstResponderBefore = firstResponderBefore === self
        let wasActiveKeyWindow = applicationIsActiveProvider() && window?.isKeyWindow == true
        suppressFocusTransferLeftMouseSequence = false
        _ = releaseForwardedMousePressIfNeeded(button: GHOSTTY_MOUSE_LEFT, reason: "new_left_mouse_down")
        let activateResult = activatePanelIfNeeded?()
        let focusResult = focusHostViewIfNeeded()
        let becameFirstResponder = wasFirstResponderBefore == false && window?.firstResponder === self
        let focusTransferredFromTerminal = firstResponderBefore is TerminalHostView
        if wasActiveKeyWindow && becameFirstResponder && focusTransferredFromTerminal {
            suppressFocusTransferLeftMouseSequence = true
            clearPendingCommandClickLinkOpen()
            logMouseFocusDiagnostic(
                "mouse-down-focus-transfer",
                event: event,
                firstResponderBefore: firstResponderBefore,
                extraMetadata: [
                    "activatePanelResult": Self.optionalBoolDescription(activateResult),
                    "focusHostResult": "\(focusResult)",
                    "focusTransferClick": "true",
                ]
            )
            return
        }
        if preparePendingCommandClickLinkOpen(with: event) {
            logMouseFocusDiagnostic(
                "mouse-down-command-click",
                event: event,
                firstResponderBefore: firstResponderBefore,
                extraMetadata: [
                    "activatePanelResult": Self.optionalBoolDescription(activateResult),
                    "focusHostResult": "\(focusResult)",
                    "preparedCommandClickLink": "true",
                ]
            )
            return
        }
        let hadGhosttySurface = ghosttySurface != nil
        let handled = forwardMouseButton(
            event,
            state: GHOSTTY_MOUSE_PRESS,
            button: GHOSTTY_MOUSE_LEFT
        )
        logMouseFocusDiagnostic(
            "mouse-down",
            event: event,
            firstResponderBefore: firstResponderBefore,
            extraMetadata: [
                "activatePanelResult": Self.optionalBoolDescription(activateResult),
                "focusHostResult": "\(focusResult)",
                "forwardedMouseButton": "\(handled)",
                "preparedCommandClickLink": "false",
            ]
        )
        guard hadGhosttySurface else {
            super.mouseDown(with: event)
            return
        }
    }

    override func mouseUp(with event: NSEvent) {
        let firstResponderBefore = window?.firstResponder
        if suppressFocusTransferLeftMouseSequence {
            suppressFocusTransferLeftMouseSequence = false
            logMouseFocusDiagnostic(
                "mouse-up-focus-transfer",
                event: event,
                firstResponderBefore: firstResponderBefore,
                extraMetadata: ["suppressedFocusTransferRelease": "true"]
            )
            return
        }
        if performPendingCommandClickLinkOpen(with: event) {
            logMouseFocusDiagnostic(
                "mouse-up-command-click",
                event: event,
                firstResponderBefore: firstResponderBefore,
                extraMetadata: ["performedCommandClickLink": "true"]
            )
            return
        }
        guard hasForwardedMousePress(button: GHOSTTY_MOUSE_LEFT) else {
            logMouseFocusDiagnostic(
                "mouse-up-without-forwarded-press",
                event: event,
                firstResponderBefore: firstResponderBefore,
                extraMetadata: ["suppressedUnbalancedRelease": "true"]
            )
            super.mouseUp(with: event)
            return
        }
        let handled = forwardMouseButton(
            event,
            state: GHOSTTY_MOUSE_RELEASE,
            button: GHOSTTY_MOUSE_LEFT
        )
        if let ghosttySurface {
            ghosttySurfaceHooks.setMousePressure(ghosttySurface, 0, 0)
        }
        logMouseFocusDiagnostic(
            "mouse-up",
            event: event,
            firstResponderBefore: firstResponderBefore,
            extraMetadata: [
                "forwardedMouseButton": "\(handled)",
                "performedCommandClickLink": "false",
                "resetMousePressure": ghosttySurface == nil ? "false" : "true",
            ]
        )
    }

    override func rightMouseDown(with event: NSEvent) {
        _ = activatePanelIfNeeded?()
        focusHostViewIfNeeded()
        suppressedMouseReleaseButtons.removeValue(forKey: Self.forwardedMousePressKey(for: GHOSTTY_MOUSE_RIGHT))
        guard let ghosttySurface else {
            rightMousePressWasForwarded = false
            super.rightMouseDown(with: event)
            return
        }
        guard shouldForwardRawRightMouseEvents(surface: ghosttySurface) else {
            rightMousePressWasForwarded = false
            super.rightMouseDown(with: event)
            return
        }
        let handled = forwardMouseButton(
            event,
            state: GHOSTTY_MOUSE_PRESS,
            button: GHOSTTY_MOUSE_RIGHT
        )
        setForwardedMousePressSuppressedMouseUpForwarding(
            button: GHOSTTY_MOUSE_RIGHT,
            forwardToSuper: handled == false
        )
        rightMousePressWasForwarded = handled
        guard handled else {
            super.rightMouseDown(with: event)
            return
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        if let suppressedRelease = suppressedMouseReleaseButtons.removeValue(
            forKey: Self.forwardedMousePressKey(for: GHOSTTY_MOUSE_RIGHT)
        ) {
            rightMousePressWasForwarded = false
            if suppressedRelease.forwardToSuper {
                super.rightMouseUp(with: event)
            }
            return
        }
        guard let ghosttySurface else {
            rightMousePressWasForwarded = false
            super.rightMouseUp(with: event)
            return
        }
        let shouldForward = rightMousePressWasForwarded
            || hasForwardedMousePress(button: GHOSTTY_MOUSE_RIGHT)
            || shouldForwardRawRightMouseEvents(surface: ghosttySurface)
        rightMousePressWasForwarded = false
        guard shouldForward else {
            super.rightMouseUp(with: event)
            return
        }
        guard forwardMouseButton(
            event,
            state: GHOSTTY_MOUSE_RELEASE,
            button: GHOSTTY_MOUSE_RIGHT
        ) else {
            super.rightMouseUp(with: event)
            return
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        _ = activatePanelIfNeeded?()
        focusHostViewIfNeeded()
        let button = Self.ghosttyMouseButton(for: event.buttonNumber)
        suppressedMouseReleaseButtons.removeValue(forKey: Self.forwardedMousePressKey(for: button))
        guard forwardMouseButton(event, state: GHOSTTY_MOUSE_PRESS, button: button) else {
            setForwardedMousePressSuppressedMouseUpForwarding(button: button, forwardToSuper: true)
            super.otherMouseDown(with: event)
            return
        }
        setForwardedMousePressSuppressedMouseUpForwarding(button: button, forwardToSuper: false)
    }

    override func otherMouseUp(with event: NSEvent) {
        let button = Self.ghosttyMouseButton(for: event.buttonNumber)
        if let suppressedRelease = suppressedMouseReleaseButtons.removeValue(
            forKey: Self.forwardedMousePressKey(for: button)
        ) {
            if suppressedRelease.forwardToSuper {
                super.otherMouseUp(with: event)
            }
            return
        }
        guard forwardMouseButton(event, state: GHOSTTY_MOUSE_RELEASE, button: button) else {
            super.otherMouseUp(with: event)
            return
        }
    }

    override func mouseEntered(with event: NSEvent) {
        #if TOASTTY_HAS_GHOSTTY_KIT
        clearSyntheticLinkHoverRefreshSuppression()
        _ = forwardMouseHoverPosition(event)
        #endif
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        #if TOASTTY_HAS_GHOSTTY_KIT
        clearSyntheticLinkHoverRefreshSuppression()
        setGhosttyMouseOverLink(nil)
        if NSEvent.pressedMouseButtons == 0,
           let ghosttySurface {
            let hoverModifierFlags = Self.ghosttyLinkHoverModifierFlags(for: event.modifierFlags)
            let mods = Self.ghosttyModifierFlags(for: hoverModifierFlags)
            ghosttySurfaceHooks.sendMousePosition(ghosttySurface, -1, -1, mods)
        }
        #endif
        super.mouseExited(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        #if TOASTTY_HAS_GHOSTTY_KIT
        clearSyntheticLinkHoverRefreshSuppression()
        #endif
        guard forwardMouseHoverPosition(event) else {
            super.mouseMoved(with: event)
            return
        }
    }

    override func mouseDragged(with event: NSEvent) {
        #if TOASTTY_HAS_GHOSTTY_KIT
        clearSyntheticLinkHoverRefreshSuppression()
        #endif
        if suppressFocusTransferLeftMouseSequence {
            return
        }
        if let pendingCommandClickLinkOpen {
            if Self.commandClickDragCancellationExceeded(
                from: pendingCommandClickLinkOpen.initialEventWindowLocation,
                to: event.locationInWindow
            ) {
                ToasttyLog.info(
                    "Canceled terminal command-click link open after drag movement",
                    category: .input,
                    metadata: commandClickLogMetadata(
                        phase: "mouseDragged",
                        event: event,
                        url: pendingCommandClickLinkOpen.url,
                        extraMetadata: [
                            "alternate_placement": pendingCommandClickLinkOpen.usesAlternatePlacement ? "true" : "false",
                            "initialEventWindowLocation": DraggableInteractionLog.pointDescription(
                                pendingCommandClickLinkOpen.initialEventWindowLocation
                            ),
                        ]
                    )
                )
                clearPendingCommandClickLinkOpen()
            }
            return
        }
        guard forwardMousePosition(event) else {
            super.mouseDragged(with: event)
            return
        }
    }

    override func rightMouseDragged(with event: NSEvent) {
        #if TOASTTY_HAS_GHOSTTY_KIT
        clearSyntheticLinkHoverRefreshSuppression()
        #endif
        guard forwardMousePosition(event) else {
            super.rightMouseDragged(with: event)
            return
        }
    }

    override func otherMouseDragged(with event: NSEvent) {
        #if TOASTTY_HAS_GHOSTTY_KIT
        clearSyntheticLinkHoverRefreshSuppression()
        #endif
        guard forwardMousePosition(event) else {
            super.otherMouseDragged(with: event)
            return
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let ghosttySurface else {
            super.scrollWheel(with: event)
            return
        }
        var deltaX = event.scrollingDeltaX
        var deltaY = event.scrollingDeltaY
        let hasPrecision = event.hasPreciseScrollingDeltas

        if hasPrecision {
            // Match Ghostty's native host behavior to preserve trackpad scroll feel.
            deltaX *= 2
            deltaY *= 2
        }

        let mods = Self.ghosttyScrollModifierFlags(
            precision: hasPrecision,
            momentumPhase: event.momentumPhase
        )
        ghostty_surface_mouse_scroll(
            ghosttySurface,
            Double(deltaX),
            Double(deltaY),
            mods
        )
    }

    override func pressureChange(with event: NSEvent) {
        guard let ghosttySurface else {
            super.pressureChange(with: event)
            return
        }
        ghosttySurfaceHooks.setMousePressure(
            ghosttySurface,
            UInt32(max(event.stage, 0)),
            Double(event.pressure)
        )
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let ghosttySurface else {
            return super.menu(for: event)
        }
        guard !shouldForwardRawRightMouseEvents(surface: ghosttySurface) else {
            return nil
        }

        focusHostViewIfNeeded()
        let selectedText = selectedText(from: ghosttySurface)
        return makeContextMenu(
            copyEnabled: Self.hasCopyableSelectionText(selectedText),
            pasteEnabled: Self.hasStringContentInPasteboard(),
            selectionText: selectedText
        )
    }

    @objc func copy(_ sender: Any?) {
        guard let ghosttySurface,
              hasCopyableSelection(on: ghosttySurface) else {
            return
        }
        if invokeGhosttyBindingAction("copy_to_clipboard", on: ghosttySurface) {
            return
        }
        _ = copySelectionToPasteboard()
    }

    @objc func paste(_ sender: Any?) {
        guard let ghosttySurface else { return }
        handleLocalInput?(.paste)
        _ = invokeGhosttyBindingAction("paste_from_clipboard", on: ghosttySurface)
    }

    @objc func createTaskFromSelection(_ sender: Any?) {
        // The menu item carries the selection read when the menu opened;
        // a later click must not depend on the selection still being there.
        guard let selectionText = (sender as? NSMenuItem)?.representedObject as? String else { return }
        newTaskFromSelection?(selectionText)
    }

    @objc func searchWithGoogle(_ sender: Any?) {
        guard let ghosttySurface,
              let selectedText = selectedText(from: ghosttySurface) else {
            return
        }
        _ = openGoogleSearch(for: selectedText)
    }

    @discardableResult
    func openGoogleSearch(for selectionText: String) -> Bool {
        guard let url = Self.googleSearchURL(for: selectionText) else {
            return false
        }
        return openSearchSelectionURL?(url) ?? false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              window?.isKeyWindow == true,
              window?.firstResponder === self,
              ghosttySurface != nil,
              !hasMarkedText(),
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "c" else {
            return super.performKeyEquivalent(with: event)
        }

        // AppKit's Copy action always consumes Cmd+C, even when a fullscreen
        // program owns the selection. Let Ghostty apply its configured binding:
        // the default copies a terminal selection, or forwards the original key
        // using its keyboard protocol when there is none. Keep other shortcuts in AppKit.
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        // Repeats count too: a held key keeps changing the composer, and each
        // change must advance the remote draft epoch.
        let isPlainControlC = markedText.length == 0
            && event.modifierFlags.intersection([.command, .control, .option, .shift]) == .control
            && Self.localInterruptKind(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags,
                charactersIgnoringModifiers: event.charactersIgnoringModifiers
            ) == .controlC
            && isUnboundKey(event, action: action)
        let kind: TerminalLocalInputKind
        if isPlainControlC {
            // Inspect the existing prompt before the interrupt can synthesize idle.
            kind = .controlC
            handleLocalInput?(.controlC)
            notifyLocalInterruptIfNeeded(event, action: action)
        } else {
            notifyLocalInterruptIfNeeded(event, action: action)
            let unmodified = markedText.length == 0
                && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            switch (unmodified, event.keyCode) {
            case (true, 36), (true, 53), (true, 76): kind = .dialogAnswer
            case (true, 123...126): kind = .dialogNavigation
            default: kind = .key
            }
            handleLocalInput?(kind)
        }
        var keyPress = TerminalKeyPress(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            isRepeat: event.isARepeat,
            localInputKind: kind,
            hadComposedText: markedText.length > 0
        )
        guard let ghosttySurface else {
            reportKeyPress?(keyPress)
            super.keyDown(with: event)
            return
        }

        let translationEvent = translatedKeyEvent(for: event, on: ghosttySurface)
        let markedTextBefore = markedText.length > 0
        keyTextAccumulator = []
        defer {
            keyTextAccumulator = nil
        }

        interpretKeyEvents([translationEvent])
        syncPreedit(clearIfNeeded: markedTextBefore)

        keyPress.ghosttyModifiers = Self.ghosttyModifierFlags(for: event.modifierFlags).rawValue
        if let keyTextAccumulator, keyTextAccumulator.isEmpty == false {
            var handled = true
            for text in keyTextAccumulator {
                handled = forwardGhosttyKeyEvent(
                    keyCode: event.keyCode,
                    modifierFlags: event.modifierFlags,
                    action: action,
                    text: text,
                    unshiftedCodepoint: Self.ghosttyUnshiftedCodepoint(for: event),
                    translationModifierFlags: translationEvent.modifierFlags
                ) && handled
            }
            keyPress.sentText = true
            keyPress.ghosttyHandled = handled
            reportKeyPress?(keyPress)
            return
        }

        let text = Self.ghosttyText(for: translationEvent)
        keyPress.sentText = text?.isEmpty == false
        keyPress.composing = markedText.length > 0 || markedTextBefore
        keyPress.ghosttyHandled = forwardGhosttyKeyEvent(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            action: action,
            text: text,
            unshiftedCodepoint: Self.ghosttyUnshiftedCodepoint(for: event),
            translationModifierFlags: translationEvent.modifierFlags,
            composing: keyPress.composing
        )
        reportKeyPress?(keyPress)
    }

    override func keyUp(with event: NSEvent) {
        guard handleKeyEvent(event, action: GHOSTTY_ACTION_RELEASE) else {
            super.keyUp(with: event)
            return
        }
    }

    override func flagsChanged(with event: NSEvent) {
        #if TOASTTY_HAS_GHOSTTY_KIT
        if hasMarkedText() {
            return
        }
        guard let action = Self.ghosttyModifierActionForFlagsChanged(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags
        ) else {
            super.flagsChanged(with: event)
            return
        }

        // Withhold Shift flagsChanged from Ghostty while the pointer is
        // Cmd-hovering a link. Ghostty's underline rendering is driven by its
        // internally tracked modifier state, and a shift press there turns the
        // underline off (and does not re-enable on the follow-up hover
        // refresh), which is visually confusing even though the cached URL
        // stays armed via syntheticLinkHoverRefreshSuppression. The matching
        // release has to be swallowed too so Ghostty does not see a release
        // for a press it never observed.
        if Self.isShiftModifierKeyCode(event.keyCode) {
            if action == GHOSTTY_ACTION_PRESS,
               ghosttyMouseOverLinkURL != nil,
               event.modifierFlags.contains(.command) {
                suppressedShiftFlagsChangedKeyCodes.insert(event.keyCode)
                return
            }
            if action == GHOSTTY_ACTION_RELEASE,
               suppressedShiftFlagsChangedKeyCodes.remove(event.keyCode) != nil {
                return
            }
        }

        // Suppression must begin before handleKeyEvent because Ghostty can
        // synchronously emit mouse_over_link(nil) during a modifier key press
        // (e.g. Shift pressed while Cmd-hovering a link). Without this, the
        // cached link URL gets cleared before the follow-up hover refresh runs,
        // and the subsequent refresh often does not re-emit because Ghostty's
        // internal hover state does not detect a change.
        let suppressingLinkHoverRefresh = event.modifierFlags.contains(.command)
        if suppressingLinkHoverRefresh {
            beginSyntheticLinkHoverRefreshSuppression()
        } else {
            clearSyntheticLinkHoverRefreshSuppression()
        }

        // Apply the modifier transition first so stationary pointer hover
        // state re-evaluates against Ghostty's current modifier set.
        let handled = handleKeyEvent(event, action: action)
        if handled {
            updateTrackedModifierKeyCodes(keyCode: event.keyCode, action: action)
        }

        _ = forwardCurrentMouseHoverPosition(modifierFlags: event.modifierFlags)
        if suppressingLinkHoverRefresh {
            DispatchQueue.main.async { [weak self] in
                self?.endSyntheticLinkHoverRefreshSuppression()
            }
        }
        guard handled else {
            super.flagsChanged(with: event)
            return
        }
        #else
        super.flagsChanged(with: event)
        #endif
    }

    override func doCommand(by selector: Selector) {
        _ = selector
        // Swallow AppKit text commands after interpretKeyEvents dispatches them.
        // The follow-up Ghostty key event handling runs in keyDown.
    }

    private func handleKeyEvent(_ event: NSEvent, action: ghostty_input_action_e) -> Bool {
        let text = Self.ghosttyText(for: event)
        return forwardGhosttyKeyEvent(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            action: action,
            text: text,
            unshiftedCodepoint: Self.ghosttyUnshiftedCodepoint(for: event)
        )
    }

    private func forwardGhosttyKeyEvent(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        action: ghostty_input_action_e,
        text: String?,
        unshiftedCodepoint: UInt32,
        translationModifierFlags: NSEvent.ModifierFlags? = nil,
        composing: Bool = false
    ) -> Bool {
        guard let ghosttySurface else {
            ToasttyLog.debug(
                "Dropped key event because Ghostty surface is unavailable",
                category: .input,
                metadata: [
                    "key_code": String(keyCode),
                    "action": Self.ghosttyInputActionName(action),
                ]
            )
            return false
        }
        let mods = Self.ghosttyModifierFlags(for: modifierFlags)
        // Translation mods are only for keyboard-layout text translation (for example
        // option-as-alt) and should not strip control/command from the actual key event.
        let translationMods = if let translationModifierFlags {
            Self.ghosttyModifierFlags(for: translationModifierFlags)
        } else {
            ghosttySurfaceHooks.keyTranslationMods(ghosttySurface, mods)
        }
        var keyEvent = ghostty_input_key_s(
            action: action,
            mods: mods,
            consumed_mods: Self.ghosttyConsumedModifierFlags(forTranslationMods: translationMods),
            keycode: UInt32(keyCode),
            text: nil,
            unshifted_codepoint: unshiftedCodepoint,
            composing: composing
        )

        let handled: Bool
        if let text, !text.isEmpty {
            handled = text.withCString { pointer in
                keyEvent.text = pointer
                return ghosttySurfaceHooks.sendKey(ghosttySurface, keyEvent)
            }
        } else {
            handled = ghosttySurfaceHooks.sendKey(ghosttySurface, keyEvent)
        }

        ToasttyLog.debug(
            "Forwarded key event to Ghostty surface",
            category: .input,
            metadata: [
                "handled": handled ? "true" : "false",
                "key_code": String(keyCode),
                "action": Self.ghosttyInputActionName(action),
                "modifiers": Self.modifierDescription(modifierFlags),
                "text_length": String(text?.count ?? 0),
            ]
        )

        return handled
    }

    @discardableResult
    func resetTrackedGhosttyModifiersForApplicationDeactivation() -> Int {
        suppressFocusTransferLeftMouseSequence = false
        _ = releaseForwardedMousePressesIfNeeded(reason: "app_deactivation")
        return drainTrackedGhosttyModifiers(reason: "app_deactivation")
    }

    @discardableResult
    private func drainTrackedGhosttyModifiers(reason: String) -> Int {
        let pressedKeyCodes = trackedPressedModifierKeyCodes
        trackedPressedModifierKeyCodes.removeAll()
        // Shadow suppressions are only valid while the original press is
        // still in flight. Drop them whenever we reconcile modifier state.
        suppressedShiftFlagsChangedKeyCodes.removeAll()
        guard pressedKeyCodes.isEmpty == false else {
            return 0
        }

        var remainingKeyCodes = Set(pressedKeyCodes)
        var releasedKeyCount = 0
        for keyCode in pressedKeyCodes.reversed() {
            remainingKeyCodes.remove(keyCode)
            let modifierFlags = Self.modifierFlags(forTrackedModifierKeyCodes: remainingKeyCodes)
            if forwardGhosttyKeyEvent(
                keyCode: keyCode,
                modifierFlags: modifierFlags,
                action: GHOSTTY_ACTION_RELEASE,
                text: nil,
                unshiftedCodepoint: 0
            ) {
                releasedKeyCount += 1
            }
        }

        ToasttyLog.debug(
            "Reset tracked Ghostty modifiers",
            category: .input,
            metadata: [
                "reason": reason,
                "tracked_modifier_key_count": String(pressedKeyCodes.count),
                "released_modifier_key_count": String(releasedKeyCount),
            ]
        )
        return releasedKeyCount
    }

    private func updateTrackedModifierKeyCodes(
        keyCode: UInt16,
        action: ghostty_input_action_e
    ) {
        guard Self.isTrackableModifierKeyCode(keyCode) else {
            return
        }

        switch action {
        case GHOSTTY_ACTION_PRESS:
            trackedPressedModifierKeyCodes.removeAll(where: { $0 == keyCode })
            trackedPressedModifierKeyCodes.append(keyCode)
        case GHOSTTY_ACTION_RELEASE:
            trackedPressedModifierKeyCodes.removeAll(where: { $0 == keyCode })
        default:
            break
        }
    }

    private func isUnboundKey(_ event: NSEvent, action: ghostty_input_action_e) -> Bool {
        guard let ghosttySurface else { return false }
        let translated = translatedKeyEvent(for: event, on: ghosttySurface)
        var key = ghostty_input_key_s(
            action: action,
            mods: Self.ghosttyModifierFlags(for: event.modifierFlags),
            consumed_mods: Self.ghosttyConsumedModifierFlags(
                forTranslationMods: Self.ghosttyModifierFlags(for: translated.modifierFlags)
            ),
            keycode: UInt32(event.keyCode), text: nil,
            unshifted_codepoint: Self.ghosttyUnshiftedCodepoint(for: event), composing: false
        )
        return (Self.ghosttyText(for: translated) ?? "").withCString { text in
            key.text = text
            return !ghosttySurfaceHooks.keyIsBinding(ghosttySurface, key)
        }
    }

    private func notifyLocalInterruptIfNeeded(_ event: NSEvent, action: ghostty_input_action_e) {
        guard action == GHOSTTY_ACTION_PRESS else { return }
        guard markedText.length == 0 else { return }
        guard let kind = Self.localInterruptKind(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers
        ) else {
            return
        }
        handleLocalInterruptKey?(kind)
    }

    @discardableResult
    private func focusHostViewIfNeeded() -> Bool {
        guard let window else { return false }
        guard window.firstResponder !== self else { return true }
        return window.makeFirstResponder(self)
    }

    private func logMouseFocusDiagnostic(
        _ phase: String,
        event: NSEvent,
        firstResponderBefore: NSResponder?,
        extraMetadata: [String: String] = [:]
    ) {
        guard CursorDiagnostics.enabled else { return }

        var metadata = extraMetadata
        metadata["phase"] = phase
        metadata["eventType"] = DraggableInteractionLog.eventTypeDescription(event.type)
        metadata["eventWindowLocation"] = DraggableInteractionLog.pointDescription(event.locationInWindow)
        metadata["eventLocalLocation"] = DraggableInteractionLog.pointDescription(convert(event.locationInWindow, from: nil))
        metadata["buttonNumber"] = "\(event.buttonNumber)"
        metadata["frame"] = DraggableInteractionLog.rectDescription(frame)
        metadata["bounds"] = DraggableInteractionLog.rectDescription(bounds)
        metadata["hasGhosttySurface"] = ghosttySurface == nil ? "false" : "true"
        metadata["firstResponderBefore"] = Self.responderDescription(firstResponderBefore)
        metadata["firstResponderAfter"] = Self.responderDescription(window?.firstResponder)
        metadata["firstResponderAfterIsHost"] = "\(window?.firstResponder === self)"
        if let window {
            metadata["windowNumber"] = "\(window.windowNumber)"
            metadata["windowIsKeyWindow"] = "\(window.isKeyWindow)"
            metadata["windowCursorRectsEnabled"] = "\(window.areCursorRectsEnabled)"
            metadata.merge(
                CursorDiagnostics.hitTestMetadata(
                    window: window,
                    windowLocation: event.locationInWindow,
                    referenceView: self
                ),
                uniquingKeysWith: { _, new in new }
            )
        }

        ToasttyLog.info(
            "terminal panel mouse focus diagnostic",
            category: .input,
            metadata: metadata
        )
    }

    private static func responderDescription(_ responder: NSResponder?) -> String {
        guard let responder else { return "nil" }
        return "\(String(describing: type(of: responder)))#\(ObjectIdentifier(responder))"
    }

    private static func optionalBoolDescription(_ value: Bool?) -> String {
        guard let value else { return "nil" }
        return value ? "true" : "false"
    }

    func makeContextMenu(
        copyEnabled: Bool,
        pasteEnabled: Bool,
        selectionText: String?
    ) -> NSMenu {
        let menu = NSMenu(title: "Terminal")
        menu.autoenablesItems = false

        let copyItem = NSMenuItem(
            title: "Copy",
            action: #selector(copy(_:)),
            keyEquivalent: ""
        )
        copyItem.target = self
        copyItem.isEnabled = copyEnabled
        menu.addItem(copyItem)

        let pasteItem = NSMenuItem(
            title: "Paste",
            action: #selector(paste(_:)),
            keyEquivalent: ""
        )
        pasteItem.target = self
        pasteItem.isEnabled = pasteEnabled
        menu.addItem(pasteItem)

        if let selectionText,
           Self.normalizedSearchQuery(from: selectionText) != nil {
            let searchItem = NSMenuItem(
                title: Self.searchWithGoogleMenuItemTitle,
                action: #selector(searchWithGoogle(_:)),
                keyEquivalent: ""
            )
            searchItem.target = self
            menu.addItem(searchItem)
        }

        if newTaskFromSelection != nil,
           let selectionText,
           Self.hasCopyableSelectionText(selectionText) {
            menu.addItem(.separator())
            let taskItem = NSMenuItem(
                title: Self.newTaskFromSelectionMenuItemTitle,
                action: #selector(createTaskFromSelection(_:)),
                keyEquivalent: ""
            )
            taskItem.target = self
            taskItem.representedObject = selectionText
            menu.addItem(taskItem)
        }

        return menu
    }

    private func clearPendingCommandClickLinkOpen() {
        pendingCommandClickLinkOpen = nil
    }

    private enum CommandClickLinkResolution {
        case resolved(URL)
        case missingGhosttySurface
        case missingHoveredLink
        case malformedHoveredLink(rawURL: String)
    }

    private func refreshedHoveredGhosttyLinkURLForCommandClick(with event: NSEvent) -> CommandClickLinkResolution {
        let initialResolution = currentHoveredGhosttyLinkResolution()
        if let initialResolution,
           case .resolved = initialResolution {
            return initialResolution
        }

        guard let ghosttySurface else {
            return initialResolution ?? .missingGhosttySurface
        }

        let hoverModifierFlags = Self.ghosttyLinkHoverModifierFlags(for: event.modifierFlags)
        let mods = Self.ghosttyModifierFlags(for: hoverModifierFlags)
        let refreshedResolution = refreshedHoveredGhosttyLinkResolution(
            surface: ghosttySurface,
            event: event,
            hoverModifierFlags: hoverModifierFlags,
            ghosttyModifierFlags: mods
        )
        if let resolution = refreshedResolution {
            return resolution
        }

        return initialResolution ?? .missingHoveredLink
    }

    private func refreshedHoveredGhosttyLinkResolution(
        surface ghosttySurface: ghostty_surface_t,
        event: NSEvent,
        hoverModifierFlags: NSEvent.ModifierFlags,
        ghosttyModifierFlags mods: ghostty_input_mods_e
    ) -> CommandClickLinkResolution? {
        // Cmd-click should resolve the link under the pointer right now, not
        // depend on some earlier hover callback having populated state. Force
        // Ghostty to leave and re-enter the current hover target so stationary
        // pointers get a fresh mouse_over_link evaluation before we give up.
        // This path relies on Ghostty surfacing mouse_over_link updates
        // synchronously while the mouse position callback is in flight.
        ghosttySurfaceHooks.sendMousePosition(ghosttySurface, -1, -1, mods)
        forwardMousePosition(event, surface: ghosttySurface, modifierFlags: hoverModifierFlags)
        return currentHoveredGhosttyLinkResolution()
    }

    private func preparePendingCommandClickLinkOpen(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else {
            clearPendingCommandClickLinkOpen()
            return false
        }

        guard openCommandClickLink != nil else {
            ToasttyLog.warning(
                "Terminal command-click could not arm link open because handler is missing",
                category: .input,
                metadata: commandClickLogMetadata(
                    phase: "mouseDown",
                    event: event
                )
            )
            clearPendingCommandClickLinkOpen()
            return false
        }

        let resolution = refreshedHoveredGhosttyLinkURLForCommandClick(with: event)
        let url: URL
        switch resolution {
        case .resolved(let resolvedURL):
            url = resolvedURL
        case .missingGhosttySurface:
            ToasttyLog.warning(
                "Terminal command-click had no Ghostty surface for hovered-link refresh",
                category: .input,
                metadata: commandClickLogMetadata(
                    phase: "mouseDown",
                    event: event
                )
            )
            clearPendingCommandClickLinkOpen()
            return false
        case .missingHoveredLink:
            ToasttyLog.warning(
                "Terminal command-click had no hovered link URL",
                category: .input,
                metadata: commandClickLogMetadata(
                    phase: "mouseDown",
                    event: event
                )
            )
            clearPendingCommandClickLinkOpen()
            return false
        case .malformedHoveredLink(let rawURL):
            ToasttyLog.warning(
                "Terminal command-click hovered link URL could not be parsed",
                category: .input,
                metadata: commandClickLogMetadata(
                    phase: "mouseDown",
                    event: event,
                    rawURL: rawURL
                )
            )
            clearPendingCommandClickLinkOpen()
            return false
        }

        // Reclaim explicit terminal Command-clicks before Ghostty sees the
        // mouse press so we do not leave its internal button state half-forwarded.
        let usesAlternatePlacement = event.modifierFlags.contains(.shift)
        pendingCommandClickLinkOpen = PendingCommandClickLinkOpen(
            url: url,
            usesAlternatePlacement: usesAlternatePlacement,
            initialEventWindowLocation: event.locationInWindow
        )
        ToasttyLog.info(
            "Armed terminal command-click link open",
            category: .input,
            metadata: commandClickLogMetadata(
                phase: "mouseDown",
                event: event,
                url: url,
                extraMetadata: [
                    "alternate_placement": usesAlternatePlacement ? "true" : "false",
                ]
            )
        )
        return true
    }

    private func performPendingCommandClickLinkOpen(with event: NSEvent) -> Bool {
        guard let pendingCommandClickLinkOpen else {
            return false
        }
        let url = pendingCommandClickLinkOpen.url
        let useAlternatePlacement = pendingCommandClickLinkOpen.usesAlternatePlacement
        let initialEventWindowLocation = pendingCommandClickLinkOpen.initialEventWindowLocation
        clearPendingCommandClickLinkOpen()
        if Self.commandClickDragCancellationExceeded(
            from: initialEventWindowLocation,
            to: event.locationInWindow
        ) {
            ToasttyLog.info(
                "Canceled terminal command-click link open after mouse-up movement",
                category: .input,
                metadata: commandClickLogMetadata(
                    phase: "mouseUp",
                    event: event,
                    url: url,
                    extraMetadata: [
                        "alternate_placement": useAlternatePlacement ? "true" : "false",
                        "initialEventWindowLocation": DraggableInteractionLog.pointDescription(
                            initialEventWindowLocation
                        ),
                    ]
                )
            )
            return true
        }
        // Once the press is reclaimed for app-owned Command-click handling, the
        // matching release must stay local too, even if Command is released first.
        guard event.modifierFlags.contains(.command) else {
            ToasttyLog.warning(
                "Dropped pending terminal command-click because Command was not pressed on mouse up",
                category: .input,
                metadata: commandClickLogMetadata(
                    phase: "mouseUp",
                    event: event,
                    url: url,
                    extraMetadata: [
                        "alternate_placement": useAlternatePlacement ? "true" : "false",
                    ]
                )
            )
            return true
        }
        let handled = openCommandClickLink?(url, useAlternatePlacement) ?? false
        if handled {
            ToasttyLog.info(
                "Opened terminal command-click link",
                category: .input,
                metadata: commandClickLogMetadata(
                    phase: "mouseUp",
                    event: event,
                    url: url,
                    extraMetadata: [
                        "alternate_placement": useAlternatePlacement ? "true" : "false",
                    ]
                )
            )
        } else {
            ToasttyLog.warning(
                "Terminal command-click handler returned false",
                category: .input,
                metadata: commandClickLogMetadata(
                    phase: "mouseUp",
                    event: event,
                    url: url,
                    extraMetadata: [
                        "alternate_placement": useAlternatePlacement ? "true" : "false",
                    ]
                )
            )
        }
        return true
    }

    private static func commandClickDragCancellationExceeded(from start: NSPoint, to current: NSPoint) -> Bool {
        let deltaX = current.x - start.x
        let deltaY = current.y - start.y
        let distanceSquared = (deltaX * deltaX) + (deltaY * deltaY)
        return distanceSquared >= commandClickDragCancellationDistance * commandClickDragCancellationDistance
    }

    private func currentHoveredGhosttyLinkResolution() -> CommandClickLinkResolution? {
        guard let ghosttyMouseOverLinkURL else {
            return nil
        }
        guard let url = URL(string: ghosttyMouseOverLinkURL) else {
            return .malformedHoveredLink(rawURL: ghosttyMouseOverLinkURL)
        }
        return .resolved(url)
    }

    private func commandClickLogMetadata(
        phase: String,
        event: NSEvent,
        url: URL? = nil,
        rawURL: String? = nil,
        extraMetadata: [String: String] = [:]
    ) -> [String: String] {
        var metadata: [String: String] = [
            "phase": phase,
            "eventType": DraggableInteractionLog.eventTypeDescription(event.type),
            "eventWindowLocation": DraggableInteractionLog.pointDescription(event.locationInWindow),
            "eventLocalLocation": DraggableInteractionLog.pointDescription(convert(event.locationInWindow, from: nil)),
            "buttonNumber": "\(event.buttonNumber)",
            "modifiers": Self.modifierDescription(event.modifierFlags),
            "modifierRawValue": "\(event.modifierFlags.rawValue)",
            "command": event.modifierFlags.contains(.command) ? "true" : "false",
            "shift": event.modifierFlags.contains(.shift) ? "true" : "false",
            "hasGhosttySurface": ghosttySurface == nil ? "false" : "true",
            "cachedHoverURL": ghosttyMouseOverLinkURL ?? "nil",
            "pendingURL": pendingCommandClickLinkOpen?.url.absoluteString ?? "nil",
            "syntheticLinkHoverRefreshSuppressionCount": "\(syntheticLinkHoverRefreshSuppressionCount)",
        ]
        if let url {
            metadata["url"] = url.absoluteString
        }
        if let rawURL {
            metadata["rawHoverURL"] = rawURL
        }
        metadata.merge(extraMetadata) { _, new in new }
        return metadata
    }

    private func beginSyntheticLinkHoverRefreshSuppression() {
        syntheticLinkHoverRefreshSuppressionCount += 1
    }

    private func endSyntheticLinkHoverRefreshSuppression() {
        syntheticLinkHoverRefreshSuppressionCount = max(
            syntheticLinkHoverRefreshSuppressionCount - 1,
            0
        )
    }

    private func clearSyntheticLinkHoverRefreshSuppression() {
        syntheticLinkHoverRefreshSuppressionCount = 0
    }

    private func shouldForwardRawRightMouseEvents(surface: ghostty_surface_t) -> Bool {
        ghosttySurfaceHooks.isMouseCaptured(surface)
    }

    @discardableResult
    private func forwardMouseButton(
        _ event: NSEvent,
        state: ghostty_input_mouse_state_e,
        button: ghostty_input_mouse_button_e
    ) -> Bool {
        guard let ghosttySurface else { return false }
        let snapshot = ghosttyMouseSnapshot(for: event, modifierFlags: event.modifierFlags)
        ghosttySurfaceHooks.sendMousePosition(ghosttySurface, snapshot.x, snapshot.y, snapshot.mods)
        let handled = ghosttySurfaceHooks.sendMouseButton(ghosttySurface, state, button, snapshot.mods)
        updateForwardedMousePressTracking(
            surface: ghosttySurface,
            snapshot: snapshot,
            state: state,
            button: button
        )
        return handled
    }

    @discardableResult
    private func forwardMousePosition(_ event: NSEvent) -> Bool {
        guard let ghosttySurface else { return false }
        forwardMousePosition(event, surface: ghosttySurface)
        return true
    }

    @discardableResult
    private func forwardMouseHoverPosition(_ event: NSEvent) -> Bool {
        guard let ghosttySurface else { return false }
        let hoverModifierFlags = Self.ghosttyLinkHoverModifierFlags(for: event.modifierFlags)
        forwardMousePosition(event, surface: ghosttySurface, modifierFlags: hoverModifierFlags)
        return true
    }

    private func forwardMousePosition(_ event: NSEvent, surface: ghostty_surface_t) {
        forwardMousePosition(
            event,
            surface: surface,
            modifierFlags: event.modifierFlags
        )
    }

    private func forwardMousePosition(
        _ event: NSEvent,
        surface: ghostty_surface_t,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        let snapshot = ghosttyMouseSnapshot(for: event, modifierFlags: modifierFlags)
        ghosttySurfaceHooks.sendMousePosition(surface, snapshot.x, snapshot.y, snapshot.mods)
    }

    private func ghosttyMouseSnapshot(
        for event: NSEvent,
        modifierFlags: NSEvent.ModifierFlags
    ) -> GhosttyMouseSnapshot {
        let point = convert(event.locationInWindow, from: nil)
        return GhosttyMouseSnapshot(
            x: point.x,
            y: bounds.height - point.y,
            mods: Self.ghosttyModifierFlags(for: modifierFlags)
        )
    }

    private func updateForwardedMousePressTracking(
        surface: ghostty_surface_t,
        snapshot: GhosttyMouseSnapshot,
        state: ghostty_input_mouse_state_e,
        button: ghostty_input_mouse_button_e
    ) {
        let key = Self.forwardedMousePressKey(for: button)
        switch state {
        case GHOSTTY_MOUSE_PRESS:
            forwardedMousePresses[key] = ForwardedMousePress(
                surface: surface,
                button: button,
                x: snapshot.x,
                y: snapshot.y,
                mods: snapshot.mods,
                forwardsSuppressedMouseUpToSuper: false
            )
        case GHOSTTY_MOUSE_RELEASE:
            forwardedMousePresses[key] = nil
        default:
            break
        }
    }

    private func setForwardedMousePressSuppressedMouseUpForwarding(
        button: ghostty_input_mouse_button_e,
        forwardToSuper: Bool
    ) {
        let key = Self.forwardedMousePressKey(for: button)
        guard var press = forwardedMousePresses[key] else {
            return
        }
        press.forwardsSuppressedMouseUpToSuper = forwardToSuper
        forwardedMousePresses[key] = press
    }

    private func hasForwardedMousePress(button: ghostty_input_mouse_button_e) -> Bool {
        forwardedMousePresses[Self.forwardedMousePressKey(for: button)] != nil
    }

    @discardableResult
    private func releaseForwardedMousePressIfNeeded(
        button: ghostty_input_mouse_button_e,
        reason: String
    ) -> Bool {
        guard let press = forwardedMousePresses.removeValue(
            forKey: Self.forwardedMousePressKey(for: button)
        ) else {
            return false
        }
        releaseForwardedMousePress(press, reason: reason)
        return true
    }

    @discardableResult
    private func releaseForwardedMousePressesIfNeeded(reason: String) -> Int {
        let presses = forwardedMousePresses.values.sorted {
            $0.button.rawValue < $1.button.rawValue
        }
        forwardedMousePresses.removeAll()
        for press in presses {
            releaseForwardedMousePress(press, reason: reason)
        }
        return presses.count
    }

    private func releaseForwardedMousePress(
        _ press: ForwardedMousePress,
        reason: String
    ) {
        if press.button == GHOSTTY_MOUSE_RIGHT {
            rightMousePressWasForwarded = false
        }
        if press.button != GHOSTTY_MOUSE_LEFT {
            suppressedMouseReleaseButtons[Self.forwardedMousePressKey(for: press.button)] =
                SuppressedMouseRelease(forwardToSuper: press.forwardsSuppressedMouseUpToSuper)
        }
        ghosttySurfaceHooks.sendMousePosition(press.surface, press.x, press.y, press.mods)
        _ = ghosttySurfaceHooks.sendMouseButton(
            press.surface,
            GHOSTTY_MOUSE_RELEASE,
            press.button,
            press.mods
        )
        ghosttySurfaceHooks.setMousePressure(press.surface, 0, 0)
        ToasttyLog.debug(
            "Released stale Ghostty mouse press",
            category: .input,
            metadata: [
                "reason": reason,
                "x": String(format: "%.1f", press.x),
                "y": String(format: "%.1f", press.y),
                "button": "\(press.button.rawValue)",
                "modifiers": "\(press.mods.rawValue)",
            ]
        )
    }

    /// Forwards the current mouse position using the window's live cursor
    /// location rather than an event's potentially stale `locationInWindow`.
    /// Useful for non-mouse events (e.g. `flagsChanged`) where the event
    /// position may not reflect where the pointer actually is.
    @discardableResult
    private func forwardCurrentMousePosition(
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        guard let ghosttySurface, let window else { return false }
        let windowPoint = window.mouseLocationOutsideOfEventStream
        let point = convert(windowPoint, from: nil)
        let y = bounds.height - point.y
        let mods = Self.ghosttyModifierFlags(for: modifierFlags)
        ghosttySurfaceHooks.sendMousePosition(ghosttySurface, point.x, y, mods)
        return true
    }

    @discardableResult
    private func forwardCurrentMouseHoverPosition(
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        forwardCurrentMousePosition(
            modifierFlags: Self.ghosttyLinkHoverModifierFlags(for: modifierFlags)
        )
    }

    @discardableResult
    private func copySelectionToPasteboard() -> Bool {
        guard let ghosttySurface,
              let selectedText = selectedText(from: ghosttySurface),
              Self.hasCopyableSelectionText(selectedText) else {
            return false
        }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(selectedText, forType: .string)
        return true
    }

    private func selectedText(from surface: ghostty_surface_t) -> String? {
        var textPayload = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &textPayload) else {
            return nil
        }
        defer {
            ghostty_surface_free_text(surface, &textPayload)
        }
        guard let textPointer = textPayload.text else {
            return nil
        }

        let bytePointer = UnsafeRawPointer(textPointer).assumingMemoryBound(to: UInt8.self)
        let buffer = UnsafeBufferPointer(start: bytePointer, count: Int(textPayload.text_len))
        return String(decoding: buffer, as: UTF8.self)
    }

    private func hasCopyableSelection(on surface: ghostty_surface_t) -> Bool {
        Self.hasCopyableSelectionText(selectedText(from: surface))
    }

    private static func hasCopyableSelectionText(_ selectedText: String?) -> Bool {
        guard let selectedText else {
            return false
        }
        return selectedText.isEmpty == false
    }

    static func googleSearchURL(for selectionText: String) -> URL? {
        guard let query = normalizedSearchQuery(from: selectionText) else {
            return nil
        }

        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.google.com"
        components.path = "/search"
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        return components.url
    }

    private static func normalizedSearchQuery(from selectionText: String) -> String? {
        let normalizedSelection = selectionText
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { $0.isEmpty == false }
            .joined(separator: " ")
        guard normalizedSelection.isEmpty == false else {
            return nil
        }
        return normalizedSelection
    }

    private func translatedKeyEvent(for event: NSEvent, on surface: ghostty_surface_t) -> NSEvent {
        let translationMods = Self.modifierFlags(
            forGhosttyModifiers: ghosttySurfaceHooks.keyTranslationMods(
                surface,
                Self.ghosttyModifierFlags(for: event.modifierFlags)
            )
        )
        var translatedFlags = event.modifierFlags
        for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] {
            if translationMods.contains(flag) {
                translatedFlags.insert(flag)
            } else {
                translatedFlags.remove(flag)
            }
        }

        guard translatedFlags != event.modifierFlags else {
            return event
        }

        return NSEvent.keyEvent(
            with: event.type,
            location: event.locationInWindow,
            modifierFlags: translatedFlags,
            timestamp: event.timestamp,
            windowNumber: event.windowNumber,
            context: nil,
            characters: event.characters(byApplyingModifiers: translatedFlags) ?? "",
            charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
            isARepeat: event.isARepeat,
            keyCode: event.keyCode
        ) ?? event
    }

    private func sendSurfaceText(_ text: String, to surface: ghostty_surface_t) {
        #if TOASTTY_HAS_GHOSTTY_KIT
        let cString = text.utf8CString
        cString.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            let byteCount = max(buffer.count - 1, 0)
            guard byteCount > 0 else { return }
            ghosttySurfaceHooks.sendText(surface, baseAddress, uintptr_t(byteCount))
        }
        #else
        _ = text
        _ = surface
        #endif
    }

    @discardableResult
    private func invokeGhosttyBindingAction(_ action: String, on surface: ghostty_surface_t) -> Bool {
        let cString = action.utf8CString
        let handled = cString.withUnsafeBufferPointer { buffer -> Bool in
            guard let baseAddress = buffer.baseAddress else { return false }
            let byteCount = max(buffer.count - 1, 0) // drop C-string null terminator
            guard byteCount > 0 else { return false }
            return ghostty_surface_binding_action(surface, baseAddress, uintptr_t(byteCount))
        }
        if handled == false {
            ToasttyLog.warning(
                "Ghostty context-menu action not handled",
                category: .ghostty,
                metadata: ["action": action]
            )
        }
        return handled
    }

    private static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        guard let objects = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: fileURLReadOptions
        ) as? [URL] else {
            return []
        }
        return objects.map(\.standardizedFileURL)
    }

    private static func hasStringContentInPasteboard() -> Bool {
        guard let text = NSPasteboard.general.string(forType: .string) else {
            return false
        }
        return text.isEmpty == false
    }

    private static func ghosttyModifierFlags(for flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var raw = GHOSTTY_MODS_NONE.rawValue
        if flags.contains(.shift) { raw |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { raw |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { raw |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { raw |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { raw |= GHOSTTY_MODS_CAPS.rawValue }
        if flags.contains(.numericPad) { raw |= GHOSTTY_MODS_NUM.rawValue }
        let rawFlags = flags.rawValue
        if rawFlags & UInt(NX_DEVICERSHIFTKEYMASK) != 0 { raw |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue }
        if rawFlags & UInt(NX_DEVICERCTLKEYMASK) != 0 { raw |= GHOSTTY_MODS_CTRL_RIGHT.rawValue }
        if rawFlags & UInt(NX_DEVICERALTKEYMASK) != 0 { raw |= GHOSTTY_MODS_ALT_RIGHT.rawValue }
        if rawFlags & UInt(NX_DEVICERCMDKEYMASK) != 0 { raw |= GHOSTTY_MODS_SUPER_RIGHT.rawValue }
        return ghostty_input_mods_e(rawValue: raw)
    }

    private static func ghosttyConsumedModifierFlags(
        forTranslationMods translationMods: ghostty_input_mods_e
    ) -> ghostty_input_mods_e {
        var raw = translationMods.rawValue
        // These never participate in text translation, so keep them active on the
        // key event instead of marking them consumed.
        raw &= ~GHOSTTY_MODS_CTRL.rawValue
        raw &= ~GHOSTTY_MODS_CTRL_RIGHT.rawValue
        raw &= ~GHOSTTY_MODS_SUPER.rawValue
        raw &= ~GHOSTTY_MODS_SUPER_RIGHT.rawValue
        return ghostty_input_mods_e(rawValue: raw)
    }

    private static func modifierFlags(forGhosttyModifiers mods: ghostty_input_mods_e) -> NSEvent.ModifierFlags {
        var result: NSEvent.ModifierFlags = []
        if mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 { result.insert(.shift) }
        if mods.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0 { result.insert(.control) }
        if mods.rawValue & GHOSTTY_MODS_ALT.rawValue != 0 { result.insert(.option) }
        if mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { result.insert(.command) }
        if mods.rawValue & GHOSTTY_MODS_CAPS.rawValue != 0 { result.insert(.capsLock) }
        if mods.rawValue & GHOSTTY_MODS_NUM.rawValue != 0 { result.insert(.numericPad) }
        return result
    }

    private static func ghosttyMouseButton(for buttonNumber: Int) -> ghostty_input_mouse_button_e {
        switch buttonNumber {
        case 0:
            return GHOSTTY_MOUSE_LEFT
        case 1:
            return GHOSTTY_MOUSE_RIGHT
        case 2:
            return GHOSTTY_MOUSE_MIDDLE
        case 3:
            return GHOSTTY_MOUSE_EIGHT
        case 4:
            return GHOSTTY_MOUSE_NINE
        case 5:
            return GHOSTTY_MOUSE_SIX
        case 6:
            return GHOSTTY_MOUSE_SEVEN
        case 7:
            return GHOSTTY_MOUSE_FOUR
        case 8:
            return GHOSTTY_MOUSE_FIVE
        case 9:
            return GHOSTTY_MOUSE_TEN
        case 10:
            return GHOSTTY_MOUSE_ELEVEN
        default:
            return GHOSTTY_MOUSE_UNKNOWN
        }
    }

    private static func forwardedMousePressKey(for button: ghostty_input_mouse_button_e) -> UInt32 {
        button.rawValue
    }

    private static func ghosttyScrollModifierFlags(
        precision: Bool,
        momentumPhase: NSEvent.Phase
    ) -> ghostty_input_scroll_mods_t {
        var rawValue: Int32 = 0
        if precision {
            rawValue |= 0b0000_0001
        }
        rawValue |= ghosttyMouseMomentumRawValue(for: momentumPhase) << 1
        return ghostty_input_scroll_mods_t(rawValue)
    }

    private static func ghosttyMouseMomentumRawValue(for phase: NSEvent.Phase) -> Int32 {
        switch phase {
        case .began:
            return Int32(GHOSTTY_MOUSE_MOMENTUM_BEGAN.rawValue)
        case .stationary:
            return Int32(GHOSTTY_MOUSE_MOMENTUM_STATIONARY.rawValue)
        case .changed:
            return Int32(GHOSTTY_MOUSE_MOMENTUM_CHANGED.rawValue)
        case .ended:
            return Int32(GHOSTTY_MOUSE_MOMENTUM_ENDED.rawValue)
        case .cancelled:
            return Int32(GHOSTTY_MOUSE_MOMENTUM_CANCELLED.rawValue)
        case .mayBegin:
            return Int32(GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN.rawValue)
        default:
            return Int32(GHOSTTY_MOUSE_MOMENTUM_NONE.rawValue)
        }
    }

    private static func ghosttyText(for event: NSEvent) -> String? {
        ghosttyText(
            eventType: event.type,
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            characterProvider: {
                event.characters
            },
            translatedCharacterProvider: {
                event.characters(byApplyingModifiers: event.modifierFlags.subtracting(.control))
            }
        )
    }

    private static func ghosttyUnshiftedCodepoint(for event: NSEvent) -> UInt32 {
        ghosttyUnshiftedCodepoint(eventType: event.type) {
            event.characters(byApplyingModifiers: [])
        }
    }

    #if TOASTTY_HAS_GHOSTTY_KIT
    static func ghosttyModifierActionForFlagsChanged(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> ghostty_input_action_e? {
        let changedModifierRawValue: UInt32
        switch keyCode {
        case 0x39:
            changedModifierRawValue = GHOSTTY_MODS_CAPS.rawValue
        case 0x38, 0x3C:
            changedModifierRawValue = GHOSTTY_MODS_SHIFT.rawValue
        case 0x3B, 0x3E:
            changedModifierRawValue = GHOSTTY_MODS_CTRL.rawValue
        case 0x3A, 0x3D:
            changedModifierRawValue = GHOSTTY_MODS_ALT.rawValue
        case 0x37, 0x36:
            changedModifierRawValue = GHOSTTY_MODS_SUPER.rawValue
        default:
            return nil
        }

        let mods = ghosttyModifierFlags(for: modifierFlags)
        guard mods.rawValue & changedModifierRawValue != 0 else {
            return GHOSTTY_ACTION_RELEASE
        }

        let sidePressed: Bool
        switch keyCode {
        case 0x3C:
            sidePressed = modifierFlags.rawValue & UInt(NX_DEVICERSHIFTKEYMASK) != 0
        case 0x3E:
            sidePressed = modifierFlags.rawValue & UInt(NX_DEVICERCTLKEYMASK) != 0
        case 0x3D:
            sidePressed = modifierFlags.rawValue & UInt(NX_DEVICERALTKEYMASK) != 0
        case 0x36:
            sidePressed = modifierFlags.rawValue & UInt(NX_DEVICERCMDKEYMASK) != 0
        default:
            sidePressed = true
        }

        return sidePressed ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE
    }

    private static func isTrackableModifierKeyCode(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 0x38, 0x3C, 0x3B, 0x3E, 0x3A, 0x3D, 0x37, 0x36:
            return true
        default:
            return false
        }
    }

    private static func modifierFlags(
        forTrackedModifierKeyCodes keyCodes: Set<UInt16>
    ) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if keyCodes.contains(0x38) || keyCodes.contains(0x3C) {
            flags.insert(.shift)
        }
        if keyCodes.contains(0x3B) || keyCodes.contains(0x3E) {
            flags.insert(.control)
        }
        if keyCodes.contains(0x3A) || keyCodes.contains(0x3D) {
            flags.insert(.option)
        }
        if keyCodes.contains(0x37) || keyCodes.contains(0x36) {
            flags.insert(.command)
        }
        if keyCodes.contains(0x3C) {
            flags.insert(NSEvent.ModifierFlags(rawValue: UInt(NX_DEVICERSHIFTKEYMASK)))
        }
        if keyCodes.contains(0x3E) {
            flags.insert(NSEvent.ModifierFlags(rawValue: UInt(NX_DEVICERCTLKEYMASK)))
        }
        if keyCodes.contains(0x3D) {
            flags.insert(NSEvent.ModifierFlags(rawValue: UInt(NX_DEVICERALTKEYMASK)))
        }
        if keyCodes.contains(0x36) {
            flags.insert(NSEvent.ModifierFlags(rawValue: UInt(NX_DEVICERCMDKEYMASK)))
        }
        return flags
    }

    #endif

    private static func modifierDescription(_ flags: NSEvent.ModifierFlags) -> String {
        var parts: [String] = []
        if flags.contains(.command) { parts.append("command") }
        if flags.contains(.option) { parts.append("option") }
        if flags.contains(.control) { parts.append("control") }
        if flags.contains(.shift) { parts.append("shift") }
        if flags.contains(.capsLock) { parts.append("capsLock") }
        if flags.contains(.numericPad) { parts.append("numericPad") }
        return parts.joined(separator: ",")
    }

    private static func ghosttyInputActionName(_ action: ghostty_input_action_e) -> String {
        switch action {
        case GHOSTTY_ACTION_PRESS:
            return "press"
        case GHOSTTY_ACTION_RELEASE:
            return "release"
        case GHOSTTY_ACTION_REPEAT:
            return "repeat"
        default:
            return "unknown(\(action.rawValue))"
        }
    }
    #endif

    private func syncPreedit(clearIfNeeded: Bool = true) {
        #if TOASTTY_HAS_GHOSTTY_KIT
        guard let ghosttySurface else { return }
        if markedText.length > 0 {
            let preedit = markedText.string
            let cString = preedit.utf8CString
            cString.withUnsafeBufferPointer { buffer in
                guard let baseAddress = buffer.baseAddress else { return }
                let byteCount = max(buffer.count - 1, 0)
                guard byteCount > 0 else { return }
                ghosttySurfaceHooks.setPreedit(ghosttySurface, baseAddress, uintptr_t(byteCount))
            }
        } else if clearIfNeeded {
            ghosttySurfaceHooks.setPreedit(ghosttySurface, nil, 0)
        }
        #else
        _ = clearIfNeeded
        #endif
    }

    private func syncLayerContentsScale() {
        let scale = window?.screen?.backingScaleFactor
            ?? window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 1
        layer?.contentsScale = max(scale, 1)
    }
}

extension TerminalHostView: @preconcurrency NSTextInputClient {
    func hasMarkedText() -> Bool {
        markedText.length > 0
    }

    func markedRange() -> NSRange {
        guard markedText.length > 0 else {
            return NSRange()
        }
        return NSRange(location: 0, length: markedText.length)
    }

    func selectedRange() -> NSRange {
        #if TOASTTY_HAS_GHOSTTY_KIT
        guard let ghosttySurface else {
            return NSRange()
        }
        var textPayload = ghostty_text_s()
        guard ghostty_surface_read_selection(ghosttySurface, &textPayload) else {
            return NSRange()
        }
        defer {
            ghostty_surface_free_text(ghosttySurface, &textPayload)
        }
        return NSRange(location: Int(textPayload.offset_start), length: Int(textPayload.offset_len))
        #else
        return NSRange()
        #endif
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        _ = selectedRange
        _ = replacementRange
        switch string {
        case let string as NSAttributedString:
            markedText = NSMutableAttributedString(attributedString: string)
        case let string as String:
            markedText = NSMutableAttributedString(string: string)
        default:
            return
        }

        if keyTextAccumulator == nil {
            syncPreedit()
        }
    }

    func unmarkText() {
        guard markedText.length > 0 else {
            return
        }
        markedText.mutableString.setString("")
        syncPreedit()
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        _ = actualRange
        guard range.length > 0 else {
            return nil
        }
        #if TOASTTY_HAS_GHOSTTY_KIT
        guard let ghosttySurface,
              let selection = selectedText(from: ghosttySurface),
              selection.isEmpty == false else {
            return nil
        }
        return NSAttributedString(string: selection)
        #else
        return nil
        #endif
    }

    func characterIndex(for point: NSPoint) -> Int {
        _ = point
        return 0
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        _ = actualRange
        #if TOASTTY_HAS_GHOSTTY_KIT
        guard let ghosttySurface else {
            return NSRect(x: frame.origin.x, y: frame.origin.y, width: 0, height: 0)
        }
        var x: Double = 0
        var y: Double = 0
        var width: Double = 0
        var height: Double = 0
        ghostty_surface_ime_point(ghosttySurface, &x, &y, &width, &height)
        let viewRect = NSRect(
            x: x,
            y: frame.size.height - y,
            width: width,
            height: max(height, 1)
        )
        let windowRect = convert(viewRect, to: nil)
        guard let window else {
            return windowRect
        }
        return window.convertToScreen(windowRect)
        #else
        _ = range
        return NSRect(x: frame.origin.x, y: frame.origin.y, width: 0, height: 0)
        #endif
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        _ = replacementRange
        let committedText: String
        switch string {
        case let string as NSAttributedString:
            committedText = string.string
        case let string as String:
            committedText = string
        default:
            return
        }

        unmarkText()
        if var keyTextAccumulator {
            keyTextAccumulator.append(committedText)
            self.keyTextAccumulator = keyTextAccumulator
            return
        }

        #if TOASTTY_HAS_GHOSTTY_KIT
        guard let ghosttySurface else { return }
        sendSurfaceText(committedText, to: ghosttySurface)
        #endif
    }
}
