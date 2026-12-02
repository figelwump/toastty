@testable import ConversationUI
import Foundation
import RemoteProtocol
import SwiftUI
import ToasttyMobileDomain
import XCTest
@testable import ToasttyMobileApp

final class ToasttyTranscriptVisibilityTests: XCTestCase {
    func testSavedReadingPositionFallsBackToVisibleNeighborWithItsOwnOffset() throws {
        let missing = rowID(sequence: 8)
        let surviving = rowID(sequence: 9)
        let anchors = [
            ToasttyTranscriptHandoff.Anchor(rowID: missing, offsetFromViewportTop: -70),
            ToasttyTranscriptHandoff.Anchor(rowID: surviving, offsetFromViewportTop: 45),
        ]
        let firstChunk = ToasttyTranscriptBlockID(rowID: surviving)
        let lastChunk = ToasttyTranscriptBlockID(rowID: surviving, chunkIndex: 2)
        let target = try XCTUnwrap(TranscriptHandoffTarget.resolve(anchors, blocks: [firstChunk, lastChunk]))
        XCTAssertEqual(target.firstBlockID, firstChunk)
        XCTAssertEqual(target.lastBlockID, lastChunk)
        XCTAssertEqual(target.contentOffset(firstRowTop: 165, lastRowBottom: 330), 120)

        let otherProjection = ToasttyTranscriptBlockID(rowID: ToasttyTranscriptRowID(
            projectionRunID: surviving.projectionRunID,
            projectionGeneration: surviving.projectionGeneration + 1,
            conversationID: surviving.conversationID,
            sequence: surviving.sequence
        ))
        XCTAssertNil(TranscriptHandoffTarget.resolve(anchors, blocks: [otherProjection]))
    }

    func testSavedReadingPositionClampsToTheLiveRowExtent() throws {
        let first = ToasttyTranscriptBlockID(rowID: rowID(sequence: 9))
        let last = ToasttyTranscriptBlockID(rowID: first.rowID, chunkIndex: 1)
        let target = try XCTUnwrap(TranscriptHandoffTarget.resolve([
            .init(rowID: first.rowID, offsetFromViewportTop: -240),
        ], blocks: [first, last]))
        XCTAssertEqual(target.contentOffset(firstRowTop: 100, lastRowBottom: 500), 340)
        XCTAssertEqual(target.contentOffset(firstRowTop: 100, lastRowBottom: 250), 249)
    }

    func testReadyEntryTargetsFirstChunkOfLatestResponseBeforeTrailingActivity() {
        let latestResponseID = rowID(sequence: 3)
        let text = (1...30).map { "## Section \($0)\n\n" + String(repeating: "Response detail. ", count: 30) }
            .joined(separator: "\n\n")
        let state = entryState([
            .assistantMessage(text: "Earlier response", phase: .final),
            .userMessage(text: "Explain the result", origin: .local),
            .assistantMessage(text: text, phase: .unknown),
            .assistantMessage(text: "Later work note", phase: .commentary),
            .sessionBindingChanged(reason: .runtimeResumed),
        ])
        XCTAssertGreaterThan(state.blocks.filter { $0.id.rowID == latestResponseID }.count, 1)

        var position = TranscriptEntryScrollPosition(status: .ready)
        XCTAssertEqual(
            position.target(for: state, isSubmitting: false),
            .responseStart(ToasttyTranscriptBlockID(rowID: latestResponseID))
        )
    }

    func testResponseEntryUsesVisibleFoldedWorkOrLastExpandedToolCard() throws {
        let state = entryState([
            .userMessage(text: "Explain the result", origin: .local),
            .toolStarted(callID: "read", name: "Read", detail: nil),
            .toolFinished(callID: "read", name: "Read", outcome: .succeeded, detail: nil),
            .assistantMessage(text: "Latest response", phase: .unknown),
        ])
        let turn = try XCTUnwrap(state.turns.first)
        let response = try XCTUnwrap(state.blocks.last)
        let folded = TranscriptResponseEntryContext(responseID: response.id, items: [
            .block(state.blocks[0], isWork: false), .workStrip(turn),
            .block(response, isWork: false),
        ])
        XCTAssertEqual(folded.target, .turnWork(turn.id))
        XCTAssertNil(folded.markerHostID)

        let expanded = TranscriptResponseEntryContext(
            responseID: response.id,
            items: [.workStrip(turn)] + state.blocks.map { .block($0, isWork: false) }
        )
        XCTAssertEqual(expanded.target, .transcript(state.blocks[1].id))
        XCTAssertNil(expanded.markerHostID)

        let showingToolDetails = TranscriptResponseEntryContext(
            responseID: response.id,
            items: state.blocks.map { .block($0, isWork: true) },
            expandedToolBatchIDs: [state.blocks[1].id]
        )
        XCTAssertEqual(showingToolDetails.target, .responseContext(response.id))
        XCTAssertEqual(showingToolDetails.markerHostID, .transcript(state.blocks[1].id))

        // Where running work folds, a batch is its list of calls, as tall
        // as an open card: entry stops just above the response.
        let listedCalls = TranscriptResponseEntryContext(
            responseID: response.id,
            items: state.blocks.map { .block($0, isWork: true) },
            toolBatchesAreCards: false
        )
        XCTAssertEqual(listedCalls, showingToolDetails)
    }

    func testResponseEntryWithoutAdjacentWorkUsesOnlyPrecedingContent() throws {
        let state = entryState([
            .userMessage(text: "Earlier request", origin: .local),
            .toolStarted(callID: "read", name: "Read", detail: nil),
            .assistantMessage(text: "Earlier response", phase: .final),
            .userMessage(text: "New request", origin: .local),
            .assistantMessage(text: "Latest response", phase: .final),
        ])
        let response = try XCTUnwrap(state.blocks.last)
        let context = TranscriptResponseEntryContext(
            responseID: response.id, items: state.blocks.map { .block($0, isWork: false) }
        )
        XCTAssertEqual(context.target, .responseContext(response.id))
        XCTAssertEqual(context.markerHostID, .transcript(state.blocks[3].id))
    }

    func testResponseEntryAtHistoryBoundaryUsesResponseItself() throws {
        let state = entryState([.assistantMessage(text: "Latest response", phase: .final)])
        let response = try XCTUnwrap(state.blocks.first)
        let context = TranscriptResponseEntryContext(
            responseID: response.id, items: [.block(response, isWork: false)]
        )
        XCTAssertEqual(context.target, .transcript(response.id))
        XCTAssertNil(context.markerHostID)
    }

    func testEntryWaitsForContentAndDoesNotMoveAgainForALaterTurn() {
        var position = TranscriptEntryScrollPosition(status: .ready)
        XCTAssertNil(position.target(for: .loading, isSubmitting: false))

        let state = entryState([.assistantMessage(text: "Latest response", phase: .final)])
        XCTAssertEqual(
            position.target(for: state, isSubmitting: false),
            .responseStart(ToasttyTranscriptBlockID(rowID: rowID(sequence: 1)))
        )
        XCTAssertNil(position.target(for: state, isSubmitting: false))
        XCTAssertNil(position.target(for: entryState([
            .assistantMessage(text: "Latest response", phase: .final),
            .userMessage(text: "A later request", origin: .local),
            .assistantMessage(text: "A later response", phase: .final),
        ]), isSubmitting: false))
    }

    func testReadyEntryWaitsForCatchUpEvenWhenOlderContentIsAlreadyVisible() {
        for phase in [ToasttyConversationPresentationPhase.loading, .resyncing] {
            var position = TranscriptEntryScrollPosition(status: .ready)
            let partial = entryState([
                .userMessage(text: "Previous request", origin: .local),
                .assistantMessage(text: "Previous response", phase: .final),
            ], phase: phase)
            XCTAssertNil(position.target(for: partial, isSubmitting: false))

            let complete = entryState(partial.rows.map(\.content) + [
                .userMessage(text: "Latest request", origin: .local),
                .assistantMessage(text: "Latest response", phase: .final),
            ])
            XCTAssertEqual(
                position.target(for: complete, isSubmitting: false),
                .responseStart(ToasttyTranscriptBlockID(rowID: rowID(sequence: 4)))
            )
        }
    }

    func testCatchUpCompletionCanResolveEntryWithoutChangingRows() {
        let rows: [ToasttyTranscriptRow.Content] = [
            .userMessage(text: "Latest request", origin: .local),
            .assistantMessage(text: "Latest response", phase: .final),
        ]
        var position = TranscriptEntryScrollPosition(status: .ready)
        XCTAssertNil(position.target(
            for: entryState(rows, phase: .resyncing), isSubmitting: false
        ))
        XCTAssertEqual(
            position.target(for: entryState(rows), isSubmitting: false),
            .responseStart(ToasttyTranscriptBlockID(rowID: rowID(sequence: 2)))
        )
    }

    func testOfflineEntryUsesAvailableContentUntilOpeningCatchUpCompletes() {
        for phase in [ToasttyConversationPresentationPhase.stale, .failure(message: "Offline")] {
            var position = TranscriptEntryScrollPosition(status: .ready)
            let retained: [ToasttyTranscriptRow.Content] = [
                .userMessage(text: "Previous request", origin: .local),
                .assistantMessage(text: "Previous response", phase: .final),
            ]
            XCTAssertEqual(
                position.target(for: entryState(retained, phase: phase), isSubmitting: false),
                .responseStart(ToasttyTranscriptBlockID(rowID: rowID(sequence: 2)))
            )
            XCTAssertTrue(position.isPending)
            let target = position.target(
                for: entryState(retained + [
                    .userMessage(text: "Latest request", origin: .local),
                    .assistantMessage(text: "Latest response", phase: .final),
                ]),
                isSubmitting: false
            )
            XCTAssertEqual(target, .responseStart(ToasttyTranscriptBlockID(rowID: rowID(sequence: 4))))
            XCTAssertFalse(position.isPending)
        }
    }

    func testReaderInteractionCancelsDeferredEntryThroughEmptyAndOfflineUpdates() {
        for phase in [ToasttyConversationPresentationPhase.loading, .resyncing, .stale,
                      .failure(message: "Offline")] {
            var position = TranscriptEntryScrollPosition(status: .ready)
            let rows: [ToasttyTranscriptRow.Content] = [.assistantMessage(text: "Retained response", phase: .final)]
            _ = position.target(for: entryState(rows, phase: phase), isSubmitting: false)
            position.cancelForInteraction()
            XCTAssertNil(position.target(for: .loading, isSubmitting: false))
            XCTAssertNil(position.target(for: entryState(rows, phase: .resyncing), isSubmitting: false))
            XCTAssertTrue(position.isPending, "Completion must still consume the first live revision")
            XCTAssertNil(position.target(for: entryState(rows + [
                .userMessage(text: "Latest request", origin: .local),
                .assistantMessage(text: "Latest response", phase: .final),
            ]), isSubmitting: false))
            XCTAssertFalse(position.isPending)
        }
    }

    func testEmptyLiveEntryResolvesToFollowingInsteadOfWaitingForAFutureReply() {
        var position = TranscriptEntryScrollPosition(status: .ready)
        XCTAssertEqual(position.target(for: entryState([]), isSubmitting: false), .liveEdge)
        XCTAssertFalse(position.isPending)
        XCTAssertNil(position.target(for: entryState([
            .assistantMessage(text: "Future response", phase: .final),
        ]), isSubmitting: false))
    }

    func testSubmissionDuringCatchUpResolvesToLiveEdgeAndDoesNotReopenEntry() {
        let rows: [ToasttyTranscriptRow.Content] = [.assistantMessage(text: "Previous response", phase: .final)]
        var position = TranscriptEntryScrollPosition(status: .ready)
        XCTAssertNil(position.target(for: entryState(rows, phase: .resyncing), isSubmitting: false))
        XCTAssertEqual(position.target(for: entryState(rows, phase: .resyncing), isSubmitting: true), .liveEdge)
        XCTAssertNil(position.target(for: entryState(rows), isSubmitting: false))
    }

    func testNonReadyEntriesAndReadyEntriesWithoutAResponseUseLiveEdge() {
        let state = entryState([.assistantMessage(text: "Latest response", phase: .final)])
        for status in [MobileSessionStatus.working, .needsApproval, .idle, .error] {
            var position = TranscriptEntryScrollPosition(status: ToasttyTranscriptSessionStatus(status))
            XCTAssertEqual(position.target(for: state, isSubmitting: false), .liveEdge)
        }
        var position = TranscriptEntryScrollPosition(status: .ready)
        XCTAssertEqual(
            position.target(
                for: entryState([.assistantMessage(text: "Work note", phase: .commentary)]),
                isSubmitting: false
            ),
            .liveEdge
        )
    }

    func testSubmissionAtReadyEntryKeepsTheLiveEdge() {
        var position = TranscriptEntryScrollPosition(status: .ready)
        XCTAssertEqual(
            position.target(
                for: entryState([.assistantMessage(text: "Previous response", phase: .final)]),
                isSubmitting: true
            ),
            .liveEdge
        )
    }

    func testReadyEntryWithoutAResponseToTheLatestRequestDoesNotOpenAnOlderAnswer() {
        var position = TranscriptEntryScrollPosition(status: .ready)
        XCTAssertEqual(
            position.target(
                for: entryState([
                    .assistantMessage(text: "Previous answer", phase: .final),
                    .userMessage(text: "New request", origin: .local),
                    .assistantMessage(text: "Work note", phase: .commentary),
                    .toolStarted(callID: "new-work", name: "Read", detail: nil),
                ]),
                isSubmitting: false
            ),
            .liveEdge
        )
    }

    func testReadyEntryKeepsPendingSendItemsVisible() {
        let state = ToasttyConversationPresentationState(
            rows: entryState([.assistantMessage(text: "Previous response", phase: .final)]).rows,
            sendItems: [ToasttySendPresentationItem(
                clientRequestID: "pending-send",
                text: "New request",
                content: .receipt(ToasttySendReceiptPresentation(kind: .uncertain))
            )],
            phase: .live,
            revision: .initial,
            historyTruncated: false
        )
        var position = TranscriptEntryScrollPosition(status: .ready)
        XCTAssertEqual(position.target(for: state, isSubmitting: false), .liveEdge)
    }

    func testScrollGeometryExcludesComposerAndKeyboardInsetsFromVisibleBottom() {
        let metrics = TranscriptScrollMetrics(geometry: ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: 1_316),
            contentSize: CGSize(width: 402, height: 1_701),
            contentInsets: EdgeInsets(top: 114, leading: 0, bottom: 489, trailing: 0),
            containerSize: CGSize(width: 402, height: 874)
        ))

        XCTAssertEqual(metrics.visibleMaxY, 1_701)
        XCTAssertEqual(metrics.visibleHeight, 271)
        XCTAssertEqual(metrics.distanceFromBottom, 0)
        XCTAssertTrue(metrics.hasReachedPhysicalLiveEdge)

        let hiddenTail = TranscriptScrollMetrics(geometry: ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: 1_216),
            contentSize: CGSize(width: 402, height: 1_701),
            contentInsets: EdgeInsets(top: 114, leading: 0, bottom: 489, trailing: 0),
            containerSize: CGSize(width: 402, height: 874)
        ))
        XCTAssertEqual(hiddenTail.distanceFromBottom, 100)
        XCTAssertFalse(hiddenTail.hasReachedPhysicalLiveEdge)
        XCTAssertFalse(hiddenTail.isNearLiveEdge, "Content hidden behind the keyboard is not visible")
    }

    func testInsetOnlyComposerCollapseChangesViewportWhilePinnedBottomRemainsZero() {
        let expanded = TranscriptScrollMetrics(geometry: ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: 1_316),
            contentSize: CGSize(width: 402, height: 1_701),
            contentInsets: EdgeInsets(top: 114, leading: 0, bottom: 489, trailing: 0),
            containerSize: CGSize(width: 402, height: 874)
        ))
        let collapsed = TranscriptScrollMetrics(geometry: ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: 951),
            contentSize: CGSize(width: 402, height: 1_701),
            contentInsets: EdgeInsets(top: 114, leading: 0, bottom: 124, trailing: 0),
            containerSize: CGSize(width: 402, height: 874)
        ))

        XCTAssertEqual(expanded.distanceFromBottom, 0)
        XCTAssertEqual(collapsed.distanceFromBottom, 0)
        XCTAssertTrue(collapsed.hasViewportHeightChange(comparedTo: expanded))
        XCTAssertTrue(collapsed.hasLiveEdgeLayoutChange(comparedTo: expanded))
    }

    func testInsetIncreaseWithoutContainerChangeIsAViewportChangeThatHidesTheBottom() {
        // iOS 27 keyboard dismissal while the composer grows: the keyboard
        // inset leaves first, then the composer inset returns larger, and the
        // container height stays put between those two callbacks.
        let keyboardGone = TranscriptScrollMetrics(geometry: ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: 1_200),
            contentSize: CGSize(width: 402, height: 1_898),
            contentInsets: EdgeInsets(top: 116, leading: 0, bottom: 176, trailing: 0),
            containerSize: CGSize(width: 402, height: 874)
        ))
        let composerGrew = TranscriptScrollMetrics(geometry: ScrollGeometry(
            contentOffset: CGPoint(x: 0, y: 1_200),
            contentSize: CGSize(width: 402, height: 1_898),
            contentInsets: EdgeInsets(top: 116, leading: 0, bottom: 233, trailing: 0),
            containerSize: CGSize(width: 402, height: 874)
        ))

        XCTAssertEqual(keyboardGone.distanceFromBottom, 0)
        XCTAssertEqual(composerGrew.distanceFromBottom, 57)
        XCTAssertFalse(composerGrew.hasReachedPhysicalLiveEdge)
        XCTAssertTrue(composerGrew.hasViewportChange(comparedTo: keyboardGone))
        XCTAssertFalse(
            TranscriptScrollMetrics(geometry: ScrollGeometry(
                contentOffset: CGPoint(x: 0, y: 1_100),
                contentSize: CGSize(width: 402, height: 1_898),
                contentInsets: EdgeInsets(top: 116, leading: 0, bottom: 176, trailing: 0),
                containerSize: CGSize(width: 402, height: 874)
            )).hasViewportChange(comparedTo: keyboardGone),
            "An offset-only change is reader movement, not a viewport change"
        )
    }

    func testSynchronousLiveEdgeRepairYieldsToAnimatedJumps() {
        var coordinator = TranscriptScrollCoordinator()
        XCTAssertTrue(coordinator.allowsSynchronousLiveEdgeRepair)
        coordinator.requestInitialLiveEdge()
        XCTAssertTrue(coordinator.allowsSynchronousLiveEdgeRepair)
        coordinator.requestSend(1)
        XCTAssertTrue(coordinator.allowsSynchronousLiveEdgeRepair)
        coordinator.requestJump()
        XCTAssertFalse(coordinator.allowsSynchronousLiveEdgeRepair)
        coordinator.cancelForInteraction()
        XCTAssertTrue(coordinator.allowsSynchronousLiveEdgeRepair)
    }

    func testScrollMetricsAllowOverscrollAndUseExclusiveNearBottomThreshold() {
        XCTAssertTrue(
            TranscriptScrollMetrics(
                contentHeight: 2_160,
                visibleMaxY: 2_300.7,
                visibleHeight: 800
            ).isAtLiveEdge,
            "Bottom overscroll can extend the viewport beyond the content"
        )
        XCTAssertTrue(
            TranscriptScrollMetrics(
                contentHeight: 2_160,
                visibleMaxY: 2_089,
                visibleHeight: 800
            ).isAtLiveEdge
        )
        XCTAssertFalse(
            TranscriptScrollMetrics(
                contentHeight: 2_160,
                visibleMaxY: 2_088,
                visibleHeight: 800
            ).isAtLiveEdge,
            "The 72-point threshold is exclusive"
        )
    }

    func testScrollMetricsUseTightTolerantPhysicalCompletionThreshold() {
        XCTAssertTrue(
            TranscriptScrollMetrics(
                contentHeight: 2_160,
                visibleMaxY: 2_159.25,
                visibleHeight: 800
            ).hasReachedPhysicalLiveEdge
        )
        XCTAssertTrue(
            TranscriptScrollMetrics(
                contentHeight: 2_160,
                visibleMaxY: 2_300.7,
                visibleHeight: 800
            ).hasReachedPhysicalLiveEdge,
            "Bottom overscroll is still the physical tail"
        )
        XCTAssertFalse(
            TranscriptScrollMetrics(
                contentHeight: 2_160,
                visibleMaxY: 2_158.75,
                visibleHeight: 800
            ).hasReachedPhysicalLiveEdge
        )
        XCTAssertTrue(
            TranscriptScrollMetrics(
                contentHeight: 2_160,
                visibleMaxY: 2_089,
                visibleHeight: 800
            ).isNearLiveEdge,
            "The broader threshold remains available for the user-facing state"
        )
    }

    func testScrollMetricsIgnoreSubpointViewportJitter() {
        let baseline = TranscriptScrollMetrics(
            contentHeight: 2_160,
            visibleMaxY: 2_160,
            visibleHeight: 800
        )

        XCTAssertFalse(
            TranscriptScrollMetrics(
                contentHeight: 2_160,
                visibleMaxY: 2_160,
                visibleHeight: 799.51
            ).hasViewportHeightChange(comparedTo: baseline)
        )
        XCTAssertTrue(
            TranscriptScrollMetrics(
                contentHeight: 2_160,
                visibleMaxY: 2_160,
                visibleHeight: 799.5
            ).hasViewportHeightChange(comparedTo: baseline)
        )
    }

    func testScrollMetricsTreatContentAndViewportChangesAsLiveEdgeLayoutChanges() {
        let baseline = TranscriptScrollMetrics(
            contentHeight: 2_160,
            visibleMaxY: 2_160,
            visibleHeight: 800
        )

        XCTAssertFalse(
            TranscriptScrollMetrics(
                contentHeight: 2_160.49,
                visibleMaxY: 2_160,
                visibleHeight: 799.51
            ).hasLiveEdgeLayoutChange(comparedTo: baseline)
        )
        XCTAssertTrue(
            TranscriptScrollMetrics(
                contentHeight: 2_160.5,
                visibleMaxY: 2_160,
                visibleHeight: 800
            ).hasLiveEdgeLayoutChange(comparedTo: baseline)
        )
        XCTAssertTrue(
            TranscriptScrollMetrics(
                contentHeight: 2_160,
                visibleMaxY: 2_160,
                visibleHeight: 799.5
            ).hasLiveEdgeLayoutChange(comparedTo: baseline)
        )
    }

    func testEquivalentReinforcementsCoalesceBeforeExecution() {
        var coordinator = TranscriptScrollCoordinator()

        coordinator.requestSend(41)
        let send = coordinator.command
        let initialCandidate = send.flatMap { coordinator.executionCandidate(for: $0) }
        XCTAssertEqual(send?.target, .liveEdge)
        XCTAssertEqual(send?.motion, .immediate)
        XCTAssertEqual(send?.liveEdgeOwner, .send(41))
        XCTAssertTrue(coordinator.ownsLiveEdge)

        coordinator.reinforceLiveEdge()
        let reinforcedCandidate = send.flatMap { coordinator.executionCandidate(for: $0) }
        XCTAssertEqual(coordinator.command?.target, .liveEdge)
        XCTAssertEqual(coordinator.command?.motion, .immediate)
        XCTAssertEqual(coordinator.command?.liveEdgeOwner, .send(41))
        XCTAssertEqual(coordinator.command?.sequence, send?.sequence)
        XCTAssertGreaterThan(
            reinforcedCandidate?.layoutGeneration ?? 0,
            initialCandidate?.layoutGeneration ?? 0
        )
        XCTAssertFalse(coordinator.markExecuted(initialCandidate!))
        XCTAssertTrue(coordinator.markExecuted(reinforcedCandidate!))
    }

    func testBackToBackPagesKeepTheOffsetOfASurvivingVisibleRow() throws {
        let first = TranscriptPageAnchor(id: .transcript(.init(rowID: rowID(sequence: 41))), offset: -9, height: 60)
        let neighbor = TranscriptPageAnchor(id: .transcript(.init(rowID: rowID(sequence: 42))), offset: 68, height: 60)
        var coordinator = TranscriptScrollCoordinator()
        XCTAssertTrue(coordinator.beginPage(at: [first, neighbor]))
        coordinator.finishPage(keeping: [neighbor.id])
        let firstPage = try XCTUnwrap(coordinator.command)
        XCTAssertEqual(firstPage.target, .page(neighbor))

        // A second page arrives before the first layout can restore the row.
        XCTAssertTrue(coordinator.beginPage(at: []))
        coordinator.finishPage(keeping: [neighbor.id])
        let secondPage = try XCTUnwrap(coordinator.command)
        XCTAssertNil(coordinator.executionCandidate(for: firstPage))
        XCTAssertEqual(secondPage.target, .page(neighbor))
        let beforeLayout = try XCTUnwrap(coordinator.executionCandidate(for: secondPage))
        coordinator.recordPendingHistoryLayoutChange()
        XCTAssertFalse(coordinator.markExecuted(beforeLayout))
        XCTAssertTrue(coordinator.markExecuted(try XCTUnwrap(coordinator.executionCandidate(for: secondPage))))
    }

    func testLatePageDoesNotMoveTheReaderAfterADragOrACompletedJump() throws {
        let anchor = TranscriptPageAnchor(id: .transcript(.init(rowID: rowID(sequence: 41))), offset: 70, height: 60)
        for jump in [false, true] {
            var coordinator = TranscriptScrollCoordinator()
            XCTAssertTrue(coordinator.beginPage(at: [anchor]))
            if jump {
                coordinator.requestJump()
                let command = try XCTUnwrap(coordinator.command)
                XCTAssertTrue(coordinator.markExecuted(try XCTUnwrap(coordinator.executionCandidate(for: command))))
                XCTAssertTrue(coordinator.finishJump(atLiveEdge: true))
            } else {
                coordinator.cancelForInteraction()
            }
            coordinator.finishPage(keeping: [anchor.id])
            XCTAssertNil(coordinator.command)
            XCTAssertEqual(coordinator.ownsLiveEdge, jump)
        }
    }

    func testStableSettlingExecutesAfterBoundDuringSustainedLayoutChanges() {
        for completedCheck in 1 ..< TranscriptScrollCoordinator.maximumStableSettleChecks {
            XCTAssertFalse(
                TranscriptScrollCoordinator.shouldExecuteStableCandidate(
                    isQuiet: false,
                    completedSettleChecks: completedCheck
                )
            )
        }
        XCTAssertTrue(
            TranscriptScrollCoordinator.shouldExecuteStableCandidate(
                isQuiet: false,
                completedSettleChecks: TranscriptScrollCoordinator.maximumStableSettleChecks
            ),
            "Continuous generation changes must not starve the first live-edge move"
        )
        XCTAssertTrue(
            TranscriptScrollCoordinator.shouldExecuteStableCandidate(
                isQuiet: true,
                completedSettleChecks: 1
            ),
            "A quiet generation still executes after one 50ms interval"
        )
    }

    func testPendingHistoryMoveWaitsForItsLatestLayoutAndExecutesOnlyOnce() {
        var coordinator = TranscriptScrollCoordinator()
        let response = ToasttyTranscriptBlockID(rowID: rowID(sequence: 213))
        coordinator.requestHistoryAnchor(response, includesResponseContext: true)
        let command = coordinator.command!
        let earlyCandidate = coordinator.executionCandidate(for: command)!

        coordinator.recordPendingHistoryLayoutChange()
        let measuredCandidate = coordinator.executionCandidate(for: command)!
        XCTAssertEqual(coordinator.command, command, "Layout must keep the same entry owner")
        XCTAssertFalse(coordinator.markExecuted(earlyCandidate))
        XCTAssertTrue(coordinator.markExecuted(measuredCandidate))

        coordinator.recordPendingHistoryLayoutChange()
        XCTAssertNil(coordinator.executionCandidate(for: command),
                     "Late layout must not reposition a reader through the same response")
    }

    func testHistoryLayoutCannotConsumeAReplacementSendOrJump() {
        for replaceWithSend in [true, false] {
            var coordinator = TranscriptScrollCoordinator()
            coordinator.requestHistoryAnchor(
                ToasttyTranscriptBlockID(rowID: rowID(sequence: 213)),
                includesResponseContext: true
            )
            let history = coordinator.command!
            if replaceWithSend {
                coordinator.requestSend(1)
            } else {
                coordinator.requestJump()
            }
            let replacement = coordinator.command!
            let candidate = coordinator.executionCandidate(for: replacement)!
            coordinator.recordPendingHistoryLayoutChange()
            XCTAssertNil(coordinator.executionCandidate(for: history))
            XCTAssertTrue(coordinator.markExecuted(candidate),
                          "Entry layout must not invalidate the explicit move")
            XCTAssertTrue(coordinator.ownsLiveEdge)
        }
    }

    func testExpiredHistoryMoveCannotCancelAReplacementOrCompletedMove() {
        var coordinator = TranscriptScrollCoordinator()
        let response = ToasttyTranscriptBlockID(rowID: rowID(sequence: 213))
        coordinator.requestHistoryAnchor(response, includesResponseContext: true)
        let expired = coordinator.command!
        XCTAssertTrue(coordinator.hasPendingHistoryMove)
        coordinator.abandonHistoryMove(expired)
        XCTAssertNil(coordinator.command)
        XCTAssertFalse(coordinator.hasPendingHistoryMove)

        coordinator.requestHistoryAnchor(response, includesResponseContext: true)
        let completed = coordinator.command!
        XCTAssertTrue(coordinator.markExecuted(coordinator.executionCandidate(for: completed)!))
        coordinator.abandonHistoryMove(completed)
        XCTAssertEqual(coordinator.command, completed)

        coordinator.requestSend(1)
        let send = coordinator.command
        coordinator.abandonHistoryMove(expired)
        XCTAssertEqual(coordinator.command, send)
        XCTAssertEqual(coordinator.liveEdgeOwner, .send(1))
    }

    func testEntryMaterializationRetriesOnlyNewLayoutBeforeExpiry() {
        var retry = TranscriptEntryMaterializationRetry(layoutGeneration: 1)
        XCTAssertEqual(retry.nextAction(layoutGeneration: 1, isExpired: false), .wait)
        XCTAssertEqual(retry.nextAction(layoutGeneration: 2, isExpired: false), .retry)
        XCTAssertEqual(retry.nextAction(layoutGeneration: 2, isExpired: false), .wait)
        XCTAssertEqual(retry.nextAction(layoutGeneration: 2, isExpired: true), .expire)
    }

    func testExpiredEntryConsumesPendingLayoutOnceBeforeRetiring() {
        var retry = TranscriptEntryMaterializationRetry(layoutGeneration: 1)
        // A busy layout pass can delay the first continuation past expiry.
        XCTAssertEqual(retry.nextAction(layoutGeneration: 4, isExpired: true), .retry)
        XCTAssertEqual(retry.nextAction(layoutGeneration: 4, isExpired: true), .expire)
        XCTAssertEqual(retry.nextAction(layoutGeneration: 5, isExpired: true), .expire)

        var crossing = TranscriptEntryMaterializationRetry(layoutGeneration: 1)
        XCTAssertEqual(crossing.nextAction(layoutGeneration: 2, isExpired: false), .retry)
        XCTAssertEqual(crossing.nextAction(layoutGeneration: 3, isExpired: true), .retry)
        XCTAssertEqual(crossing.nextAction(layoutGeneration: 3, isExpired: true), .expire)
    }

    func testExpiredEntryWithoutPendingLayoutRetiresWithoutAnotherMove() {
        var retry = TranscriptEntryMaterializationRetry(layoutGeneration: 1)
        XCTAssertEqual(retry.nextAction(layoutGeneration: 1, isExpired: true), .expire)
    }

    func testEntryMaterializationRealizesReplyBeforeItsContextAndStopsWhenBothAreReady() {
        let state = entryState([
            .userMessage(text: "Previous request", origin: .local),
            .assistantMessage(text: "Latest response", phase: .final),
        ])
        let response = state.blocks.last!.id
        let context = TranscriptResponseEntryContext(
            responseID: response, items: state.blocks.map { .block($0, isWork: false) }
        )
        var coordinator = TranscriptScrollCoordinator()
        coordinator.requestHistoryAnchor(response, includesResponseContext: true)
        var key = TranscriptScrollTaskKey(
            command: coordinator.command, response: .transcript(response),
            responseContext: context, responseMeasured: false, contextMeasured: false
        )
        XCTAssertEqual(key.materializationTarget, .transcript(response))
        key.responseMeasured = true
        XCTAssertEqual(key.materializationTarget, .transcript(state.blocks.first!.id))
        key.contextMeasured = true
        XCTAssertNil(key.materializationTarget)
    }

    func testLateReinforcementAfterExecutionSchedulesFollowUp() {
        var coordinator = TranscriptScrollCoordinator()

        coordinator.requestInitialLiveEdge()
        let initialCommand = coordinator.command!
        let initialCandidate = coordinator.executionCandidate(for: initialCommand)!
        XCTAssertTrue(coordinator.markExecuted(initialCandidate))

        coordinator.reinforceLiveEdge()

        XCTAssertGreaterThan(coordinator.command?.sequence ?? 0, initialCommand.sequence)
        XCTAssertEqual(coordinator.command?.motion, .stable)
        XCTAssertEqual(coordinator.command?.liveEdgeOwner, .automatic)
        XCTAssertNotNil(coordinator.command.flatMap { coordinator.executionCandidate(for: $0) })
    }

    func testImmediateSendOwnerSurvivesLayoutChangesAndStableFollowUp() {
        var coordinator = TranscriptScrollCoordinator()

        coordinator.requestSend(41)
        let sendCommand = coordinator.command!
        coordinator.reinforceLiveEdge()
        coordinator.reinforceLiveEdge()
        let settledCandidate = coordinator.executionCandidate(for: sendCommand)!

        XCTAssertEqual(coordinator.liveEdgeOwner, .send(41))
        XCTAssertEqual(settledCandidate.command.liveEdgeOwner, .send(41))
        XCTAssertTrue(coordinator.markExecuted(settledCandidate))

        coordinator.reinforceLiveEdge()

        XCTAssertEqual(coordinator.liveEdgeOwner, .send(41))
        XCTAssertEqual(coordinator.command?.liveEdgeOwner, .send(41))
        XCTAssertGreaterThan(coordinator.command?.sequence ?? 0, sendCommand.sequence)
    }

    func testLatestExplicitLiveEdgeRequestWins() {
        var coordinator = TranscriptScrollCoordinator()

        coordinator.requestJump()
        let jump = coordinator.command
        XCTAssertEqual(jump?.motion, .animated)
        XCTAssertEqual(jump?.liveEdgeOwner, .jump(1))

        coordinator.reinforceLiveEdge()
        XCTAssertEqual(coordinator.command?.motion, .animated)
        XCTAssertEqual(coordinator.command?.liveEdgeOwner, .jump(1))

        coordinator.requestSend(73)
        XCTAssertEqual(coordinator.command?.motion, .immediate)
        XCTAssertEqual(coordinator.command?.liveEdgeOwner, .send(73))
        XCTAssertGreaterThan(coordinator.command?.sequence ?? 0, jump?.sequence ?? 0)
    }

    func testDirectInteractionCancelsPendingScrollOwnership() {
        for startsAtResponse in [false, true] {
            var coordinator = TranscriptScrollCoordinator()
            if startsAtResponse {
                coordinator.requestHistoryAnchor(
                    ToasttyTranscriptBlockID(rowID: rowID(sequence: 213)),
                    includesResponseContext: true
                )
            } else {
                coordinator.requestSend(9)
            }
            let pending = coordinator.command!

            coordinator.cancelForInteraction()

            XCTAssertNil(coordinator.command)
            XCTAssertFalse(coordinator.ownsLiveEdge)
            XCTAssertNil(coordinator.executionCandidate(for: pending),
                         "A pending entry retry must stop when the reader interacts")
        }
    }

    func testTrackingWithoutDragStillResolvesFollowingAtIdle() {
        XCTAssertTrue(TranscriptScrollCoordinator.shouldResolveFollowing(
            oldPhase: .tracking,
            newPhase: .idle
        ))
        XCTAssertFalse(TranscriptScrollCoordinator.shouldResolveFollowing(
            oldPhase: .animating,
            newPhase: .idle
        ))
        XCTAssertFalse(TranscriptScrollCoordinator.shouldResolveFollowing(
            oldPhase: .tracking,
            newPhase: .interacting
        ))
    }

    func testFailedSendTailAcquisitionReleasesOwnershipForRecovery() {
        var coordinator = TranscriptScrollCoordinator()
        coordinator.requestSend(9)
        let candidate = coordinator.executionCandidate(for: coordinator.command!)!
        XCTAssertTrue(coordinator.markExecuted(candidate))

        XCTAssertFalse(coordinator.finishSend(atLiveEdge: false))

        XCTAssertNil(coordinator.command)
        XCTAssertFalse(coordinator.ownsLiveEdge)
    }

    func testSuccessfulSendTailAcquisitionReturnsToAutomaticFollowing() {
        var coordinator = TranscriptScrollCoordinator()
        coordinator.requestSend(9)
        let candidate = coordinator.executionCandidate(for: coordinator.command!)!
        XCTAssertTrue(coordinator.markExecuted(candidate))

        XCTAssertTrue(coordinator.finishSend(atLiveEdge: true))

        XCTAssertNil(coordinator.command)
        XCTAssertEqual(coordinator.liveEdgeOwner, .automatic)
        XCTAssertTrue(coordinator.ownsLiveEdge)
    }

    func testCompletedSendKeepsOwningLiveEdgeThroughLaterComposerCollapseUntilInteraction() {
        var coordinator = TranscriptScrollCoordinator()
        coordinator.requestSend(9)
        let command = coordinator.command!
        XCTAssertEqual(command.motion, .immediate)
        XCTAssertTrue(coordinator.markExecuted(coordinator.executionCandidate(for: command)!))
        XCTAssertTrue(coordinator.finishSend(atLiveEdge: true))

        // The first bottom sample can arrive before enqueue clears the draft.
        // Automatic ownership must preserve size-change anchoring afterwards.
        coordinator.reinforceLiveEdge()
        XCTAssertTrue(coordinator.ownsLiveEdge)
        XCTAssertEqual(coordinator.command?.liveEdgeOwner, .automatic)
        XCTAssertEqual(coordinator.command?.motion, .stable)

        coordinator.cancelForInteraction()
        XCTAssertFalse(coordinator.ownsLiveEdge)
        XCTAssertNil(coordinator.command)
    }

    func testPendingSendCannotCompleteBeforeImmediateExecution() {
        var coordinator = TranscriptScrollCoordinator()
        coordinator.requestSend(9)
        coordinator.reinforceLiveEdge()

        XCTAssertFalse(coordinator.finishSend(atLiveEdge: true))
        XCTAssertEqual(coordinator.liveEdgeOwner, .send(9))
        XCTAssertNotNil(coordinator.command)
    }

    func testHistoryAnchorDoesNotSupersedeExplicitLiveEdgeOwnership() {
        var coordinator = TranscriptScrollCoordinator()
        coordinator.requestSend(9)
        let anchor = ToasttyTranscriptBlockID(rowID: rowID(sequence: 4))

        XCTAssertFalse(coordinator.requestHistoryAnchor(anchor))
        XCTAssertFalse(coordinator.requestHistoryAnchor(anchor, includesResponseContext: true))

        XCTAssertEqual(coordinator.command?.target, .liveEdge)
        XCTAssertEqual(coordinator.command?.motion, .immediate)
        XCTAssertEqual(coordinator.command?.liveEdgeOwner, .send(9))
        XCTAssertTrue(coordinator.ownsLiveEdge)
    }

    func testHistoryAnchorSupersedesAutomaticLiveEdgeFollowing() {
        var coordinator = TranscriptScrollCoordinator()
        coordinator.requestInitialLiveEdge()
        let anchor = ToasttyTranscriptBlockID(rowID: rowID(sequence: 4))

        XCTAssertTrue(coordinator.requestHistoryAnchor(anchor))

        XCTAssertEqual(coordinator.command?.target, .transcript(anchor))
        XCTAssertEqual(coordinator.command?.motion, .stable)
        XCTAssertNil(coordinator.command?.liveEdgeOwner)
        XCTAssertFalse(coordinator.ownsLiveEdge)
    }

    func testVisibleLiveEdgeRequiresActiveLiveMeasuredNonemptyBoundary() {
        let boundary = rowID(sequence: 7)

        XCTAssertTrue(key(boundary: boundary, measuredBoundary: boundary).isEligible)
        XCTAssertTrue(
            key(boundary: nil, measuredBoundary: nil).isEligible,
            "An authoritative empty live transcript is visibly read"
        )
        XCTAssertFalse(key(boundary: boundary, measuredBoundary: nil).isEligible)
        XCTAssertFalse(
            key(
                boundary: nil,
                measuredBoundary: nil,
                hasMeasuredScrollGeometry: false
            ).isEligible
        )
        XCTAssertFalse(
            key(boundary: boundary, measuredBoundary: rowID(sequence: 6)).isEligible
        )
        XCTAssertFalse(
            key(boundary: boundary, measuredBoundary: boundary, phase: .resyncing).isEligible
        )
        XCTAssertFalse(
            key(
                boundary: boundary,
                measuredBoundary: boundary,
                scenePhase: .background
            ).isEligible
        )
        XCTAssertFalse(
            key(boundary: boundary, measuredBoundary: boundary, isVisible: false).isEligible
        )
        XCTAssertFalse(
            key(boundary: boundary, measuredBoundary: boundary, isAtLiveEdge: false).isEligible
        )
        XCTAssertNotEqual(
            key(boundary: boundary, measuredBoundary: boundary, readAcknowledgementEpoch: .working),
            key(boundary: boundary, measuredBoundary: boundary, readAcknowledgementEpoch: .ready),
            "A new ready epoch at the same transcript boundary must retrigger acknowledgement"
        )
        // Statuses that are neither ready nor working must still differ.
        let statuses: [MobileSessionStatus] = [
            .idle, .working, .needsApproval, .ready, .error,
            .unsupported(rawValue: "idle"), .unsupported(rawValue: "future"),
        ]
        for (index, status) in statuses.enumerated() {
            for other in statuses[(index + 1)...] {
                XCTAssertNotEqual(
                    key(boundary: boundary, measuredBoundary: boundary, readAcknowledgementEpoch: status),
                    key(boundary: boundary, measuredBoundary: boundary, readAcknowledgementEpoch: other),
                    "\(status) and \(other) must be different acknowledgement epochs"
                )
            }
        }
    }

    func testConnectionReadinessRearmsVisibleBoundaryAndPreservesVisibilityRequirements() {
        let boundary = rowID(sequence: 7)
        let checking = key(boundary: boundary, measuredBoundary: boundary, canAcknowledgeRead: false)
        let live = key(boundary: boundary, measuredBoundary: boundary)
        XCTAssertFalse(checking.isEligible)
        XCTAssertTrue(live.isEligible)
        XCTAssertNotEqual(checking, live)
        XCTAssertFalse(key(boundary: boundary, measuredBoundary: boundary, isVisible: false).isEligible)
        XCTAssertFalse(key(boundary: boundary, measuredBoundary: boundary, isAtLiveEdge: false).isEligible)
        XCTAssertFalse(key(boundary: boundary, measuredBoundary: boundary, scenePhase: .background).isEligible)
    }

    private func key(
        boundary: ToasttyTranscriptRowID?,
        measuredBoundary: ToasttyTranscriptRowID?,
        phase: ToasttyConversationPresentationPhase = .live,
        scenePhase: ScenePhase = .active,
        isVisible: Bool = true,
        isAtLiveEdge: Bool = true,
        hasMeasuredScrollGeometry: Bool = true,
        readAcknowledgementEpoch: MobileSessionStatus? = .ready,
        canAcknowledgeRead: Bool = true
    ) -> TranscriptLiveEdgeVisibilityKey {
        TranscriptLiveEdgeVisibilityKey(
            phase: phase,
            scenePhase: scenePhase,
            isVisible: isVisible,
            isAtLiveEdge: isAtLiveEdge,
            hasMeasuredScrollGeometry: hasMeasuredScrollGeometry,
            measuredBoundaryID: measuredBoundary,
            latestBoundaryID: boundary,
            readAcknowledgementEpoch: readAcknowledgementEpoch.map(ToasttyTranscriptSessionStatus.init),
            canAcknowledgeRead: canAcknowledgeRead
        )
    }

    private func entryState(
        _ contents: [ToasttyTranscriptRow.Content],
        phase: ToasttyConversationPresentationPhase = .live
    ) -> ToasttyConversationPresentationState {
        ToasttyConversationPresentationState(
            rows: contents.enumerated().map { index, content in
                ToasttyTranscriptRow(
                    id: rowID(sequence: UInt64(index + 1)),
                    timestamp: Date(timeIntervalSince1970: 0),
                    provider: .codex,
                    content: content
                )
            },
            phase: phase,
            revision: .appended,
            historyTruncated: false
        )
    }

    private func rowID(sequence: UInt64) -> ToasttyTranscriptRowID {
        ToasttyTranscriptRowID(
            projectionRunID: UUID(uuidString: "D2000000-0000-0000-0000-000000000001")!,
            projectionGeneration: 1,
            conversationID: UUID(uuidString: "B1000000-0000-0000-0000-000000000001")!,
            sequence: sequence
        )
    }
}
