import Foundation
#if TOASTTY_HAS_GHOSTTY_KIT
import GhosttyKit
#endif

@MainActor
protocol TerminalSurfaceControllerDelegate: AnyObject {
    @discardableResult
    func activatePanelIfNeeded(_ panelID: UUID) -> Bool

    @discardableResult
    func openCommandClickLink(_ url: URL, useAlternatePlacement: Bool, from panelID: UUID) -> Bool

    @discardableResult
    func openSearchSelectionURL(_ url: URL, from panelID: UUID) -> Bool

    func newTaskFromSelection(_ selectionText: String, from panelID: UUID)

    func prepareFileDrop(from urls: [URL], targetPanelID: UUID) -> PreparedFileDrop?

    @discardableResult
    func handlePreparedFileDrop(_ drop: PreparedFileDrop) -> Bool

    func handleLocalInterruptKey(for panelID: UUID, kind: TerminalLocalInterruptKind)

    /// Local keyboard/paste input reached the panel's surface. Used by
    /// remote-access to invalidate an open remote-send epoch. Must be cheap.
    func handleLocalInput(for panelID: UUID, kind: TerminalLocalInputKind)
    /// What the panel's view did with a key press. Must be cheap.
    func reportKeyPress(_ press: TerminalKeyPress, for panelID: UUID)

    #if TOASTTY_HAS_GHOSTTY_KIT
    func splitSourceSurfaceState(forNewPanelID panelID: UUID) -> TerminalSplitSourceSurfaceState
    func consumeSplitSource(forNewPanelID panelID: UUID)
    func hasPendingManagedAgentRestore(for panelID: UUID) -> Bool
    func surfaceLaunchConfiguration(for panelID: UUID) -> TerminalSurfaceLaunchConfiguration
    func markInitialSurfaceLaunchCompleted(for panelID: UUID)
    func registerSurfaceHandle(_ surface: ghostty_surface_t, for panelID: UUID)
    func unregisterSurfaceHandle(_ surface: ghostty_surface_t, for panelID: UUID)
    func surfaceCreationChildPIDSnapshot() -> Set<pid_t>
    func registerSurfaceChildPIDAfterCreation(
        panelID: UUID,
        previousChildren: Set<pid_t>,
        expectedWorkingDirectory: String?,
        isRestoredLaunch: Bool,
        terminalDeviceName: @escaping () -> String?
    )
    func requestImmediateProcessWorkingDirectoryRefresh(
        panelID: UUID,
        source: String
    )
    #endif
}

extension TerminalSurfaceControllerDelegate {
    #if TOASTTY_HAS_GHOSTTY_KIT
    func hasPendingManagedAgentRestore(for panelID: UUID) -> Bool { false }
    #endif

    func reportKeyPress(_ press: TerminalKeyPress, for panelID: UUID) {
        _ = press
        _ = panelID
    }

    @discardableResult
    func activatePanelIfNeeded(_ panelID: UUID) -> Bool {
        _ = panelID
        return false
    }

    @discardableResult
    func openCommandClickLink(_ url: URL, useAlternatePlacement: Bool, from panelID: UUID) -> Bool {
        _ = url
        _ = useAlternatePlacement
        _ = panelID
        return false
    }

    @discardableResult
    func openSearchSelectionURL(_ url: URL, from panelID: UUID) -> Bool {
        _ = url
        _ = panelID
        return false
    }

    func newTaskFromSelection(_ selectionText: String, from panelID: UUID) {
        _ = selectionText
        _ = panelID
    }
}

#if TOASTTY_HAS_GHOSTTY_KIT
enum TerminalSplitSourceSurfaceState {
    case none
    case pending
    case ready(sourcePanelID: UUID, surface: ghostty_surface_t)
}
#endif
