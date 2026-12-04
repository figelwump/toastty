import CoreGraphics

/// A saved page can offer a viewport position when the host has confirmed
/// that the live transcript belongs to the same conversation and history.
public enum ToasttyTranscriptHandoff: Equatable, Sendable {
    public struct Anchor: Equatable, Sendable {
        public let rowID: ToasttyTranscriptRowID
        /// The row's top relative to the viewport's top. A clipped row has a negative offset.
        public let offsetFromViewportTop: CGFloat

        public init(rowID: ToasttyTranscriptRowID, offsetFromViewportTop: CGFloat) {
            self.rowID = rowID
            self.offsetFromViewportTop = offsetFromViewportTop
        }
    }

    case liveEdge
    /// The first visible row, followed by each visible neighbor with its own offset.
    case reading([Anchor])
}

struct TranscriptHandoffTarget: Equatable {
    let firstBlockID: ToasttyTranscriptBlockID
    let lastBlockID: ToasttyTranscriptBlockID
    let offsetFromViewportTop: CGFloat

    static func resolve(
        _ anchors: [ToasttyTranscriptHandoff.Anchor],
        blocks: [ToasttyTranscriptBlockID]
    ) -> Self? {
        for anchor in anchors where anchor.offsetFromViewportTop.isFinite {
            guard let first = blocks.first(where: { $0.rowID == anchor.rowID }),
                  let last = blocks.last(where: { $0.rowID == anchor.rowID })
            else { continue }
            return Self(firstBlockID: first, lastBlockID: last, offsetFromViewportTop: anchor.offsetFromViewportTop)
        }
        return nil
    }

    func contentOffset(firstRowTop: CGFloat, lastRowBottom: CGFloat) -> CGFloat {
        // Keep at least one point of a clipped row on screen if the live
        // rendering is shorter than the saved text.
        let maximumWithinRow = max(0, lastRowBottom - firstRowTop - 1)
        return firstRowTop + min(-offsetFromViewportTop, maximumWithinRow)
    }
}

/// The visible position of a live chat kept in memory during navigation.
public struct ToasttyTranscriptViewport: Equatable, Sendable {
    public let position: ToasttyTranscriptHandoff
    public let contentOffset: CGFloat

    public init(position: ToasttyTranscriptHandoff, contentOffset: CGFloat) {
        self.position = position
        self.contentOffset = contentOffset
    }
}
