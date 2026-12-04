import Foundation

/// One of a task's Scratchpads, as its record keeps it: a Scratchpad that
/// the task's space shows, or that it showed when it closed. The document
/// itself stays in Toastty's Scratchpad store.
public struct TaskScratchpad: Codable, Equatable, Hashable, Sendable {
    public var documentID: UUID
    public var title: String

    public init(documentID: UUID, title: String) {
        self.documentID = documentID
        self.title = title
    }

    /// A task's Scratchpads after its space now shows `shown`: the ones it
    /// still shows keep their place, and new ones follow. So the order is
    /// the order in which the task got them, whatever the order of the tabs.
    public static func updated(_ recorded: [Self], shown: [Self]) -> [Self] {
        var remaining = shown
        var next: [Self] = []
        for scratchpad in recorded {
            guard let index = remaining.firstIndex(where: { $0.documentID == scratchpad.documentID }) else { continue }
            next.append(remaining.remove(at: index))
        }
        return next + remaining
    }
}

extension WorkspaceState {
    /// The Scratchpads that the workspace shows, in its splits and in its
    /// right panels, each document once.
    public var scratchpads: [TaskScratchpad] {
        var seen: Set<UUID> = []
        return scratchpadPanels.compactMap { panel in
            seen.insert(panel.scratchpad.documentID).inserted
                ? TaskScratchpad(documentID: panel.scratchpad.documentID, title: panel.title) : nil
        }
    }

    /// The panel that shows a Scratchpad document in this workspace.
    public func scratchpadPanel(documentID: UUID) -> (panelID: UUID, title: String, scratchpad: ScratchpadState)? {
        scratchpadPanels.first { $0.scratchpad.documentID == documentID }
    }

    private var scratchpadPanels: [(panelID: UUID, title: String, scratchpad: ScratchpadState)] {
        func scratchpad(_ panelID: UUID, _ panel: PanelState?) -> (panelID: UUID, title: String, scratchpad: ScratchpadState)? {
            guard case .web(let web)? = panel, let scratchpad = web.scratchpad else { return nil }
            return (panelID, web.title, scratchpad)
        }
        return orderedTabs.flatMap { tab in
            tab.layoutTree.allSlotInfos.compactMap { scratchpad($0.panelID, tab.panels[$0.panelID]) }
                + tab.rightAuxPanel.orderedTabs.compactMap { scratchpad($0.panelID, $0.panelState) }
        }
    }
}
