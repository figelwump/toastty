#if TOASTTY_LINUX_APP_LOGIC
import CoreState
import Foundation
@testable import ToasttyAppLogic

/// The empty right panel's "Recently opened" menu over the shared
/// `AppStore`'s recent items, which reopen as on macOS
/// (`AppStore.openRecentRightPanelItem`): a closed Scratchpad by its stored
/// document, a local document by its path, a browser by its URL.
@MainActor
final class AppLogicRightPanelRecents: RightPanelRecentsSource {
    private weak var logic: LinuxAppLogic?

    init(logic: LinuxAppLogic) {
        self.logic = logic
    }

    private var items: [RecentRightPanelItem] {
        Array((logic?.store.recentRightPanelItems ?? []).prefix(RightPanelController.recentMenuLimit))
    }

    func recentEntries() -> [RightPanelRecentEntry] {
        items.map { RightPanelRecentEntry(title: $0.menuTitle, iconName: Self.iconName($0.id)) }
    }

    func openRecentEntry(at index: Int, workspaceID: UUID) {
        guard let logic, items.indices.contains(index) else { return }
        _ = logic.store.openRecentRightPanelItem(
            items[index],
            workspaceID: workspaceID,
            documentStore: logic.webPanelRuntimeRegistry.scratchpadDocumentStore
        )
    }

    static func iconName(_ id: RecentRightPanelItemID) -> String {
        switch id {
        case .localDocument: "text-x-generic-symbolic"
        case .scratchpad: "document-edit-symbolic"
        case .browser: "web-browser-symbolic"
        }
    }
}
#endif
