import AppKit
import CoreState
import SwiftUI

/// A task's Scratchpad for reading, over the workspace beside the
/// coordinator's dock. It draws the document as a Scratchpad panel does,
/// with the same limits on what its page can load and where it can go, and
/// has nothing that changes it. The workspace under it stays as it is.
struct ScratchpadPreviewView: View {
    let preview: ScratchpadPreview
    let windowID: UUID
    @ObservedObject var store: AppStore
    let controller: CoordinatorController
    let documents: ScratchpadDocumentStore

    static let margin: CGFloat = 24
    static let maximumWidth: CGFloat = 1_100

    /// The task's own panel for the document, while its space is open.
    private var panel: (title: String, revision: Int)? {
        store.state.workspacesByID.values.first { $0.taskID == preview.taskID }?
            .scratchpadPanel(documentID: preview.documentID)
            .map { ($0.title, $0.scratchpad.revision) }
    }

    var body: some View {
        let panel = panel
        ZStack {
            Color.black.opacity(0.55)
                .contentShape(Rectangle())
                .onTapGesture { close() }
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                header(title: panel?.title ?? preview.title)
                // Another document gets a page of its own.
                ScratchpadPreviewPage(preview: preview, revision: panel?.revision, documents: documents)
                    .id(preview.documentID)
            }
            .background(ToastyTheme.surfaceBackground)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(ToastyTheme.sidebarTaskReviewMark.opacity(0.7), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.5), radius: 18, y: 6)
            .frame(maxWidth: Self.maximumWidth)
            .padding(Self.margin)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("scratchpad.preview")
        }
    }

    private func header(title: String) -> some View {
        HStack(spacing: 12) {
            Text(verbatim: title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(ToastyTheme.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityIdentifier("scratchpad.preview.title")
            Spacer(minLength: 0)
            button("Open task", help: "Open the task's space, with this Scratchpad selected", identifier: "scratchpad.preview.open-task") {
                controller.openTask(of: preview, windowID: windowID)
            }
            button("Esc", help: "Close the preview", identifier: "scratchpad.preview.close") { close() }
                .accessibilityLabel("Close")
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
        .background(ToastyTheme.chromeBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(ToastyTheme.hairline).frame(height: 1)
        }
    }

    private func button(_ title: String, help: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(ToastyTheme.inactiveText)
                .padding(.horizontal, 4)
                .frame(height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(help)
        .accessibilityIdentifier(identifier)
    }

    private func close() {
        controller.closeScratchpadPreview(windowID: windowID)
    }
}

/// The preview's page. It has the keyboard while the preview shows, and
/// follows the document to each revision that its task publishes.
private struct ScratchpadPreviewPage: View {
    let preview: ScratchpadPreview
    /// `nil` while no panel of the task shows the document, such as after
    /// its space closed.
    let revision: Int?
    let documents: ScratchpadDocumentStore
    @StateObject private var runtime: ScratchpadPanelRuntime
    @State private var shownRevision: Int

    init(preview: ScratchpadPreview, revision: Int?, documents: ScratchpadDocumentStore) {
        self.preview = preview
        self.revision = revision
        self.documents = documents
        _shownRevision = State(initialValue: revision ?? 0)
        _runtime = StateObject(wrappedValue: ScratchpadPanelRuntime(
            panelID: UUID(),
            documentStore: documents,
            metadataDidChange: { _, _, _ in },
            interactionDidRequestFocus: { _ in },
            // A Toastty browser would open under the preview.
            openExternalLink: { _, url in NSWorkspace.shared.open(url) }
        ))
    }

    var body: some View {
        ScratchpadPanelHostView(
            runtime: runtime,
            webState: WebPanelState(
                definition: .scratchpad,
                title: preview.title,
                scratchpad: ScratchpadState(documentID: preview.documentID, revision: shownRevision)
            ),
            isEffectivelyVisible: true,
            isActivePanel: true
        )
        .onChange(of: revision) { _, revision in
            // The space can close in the same update as the last revision.
            shownRevision = revision ?? (try? documents.load(documentID: preview.documentID))?.revision ?? shownRevision
        }
    }
}
