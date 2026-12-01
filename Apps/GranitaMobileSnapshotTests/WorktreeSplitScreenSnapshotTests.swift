import ClientWorktreesDomain
import ClientViewerPresentation
import ClientWorktreesPresentation
import CoreDiffDomain
import Foundation
import SwiftUI
import Testing

/// Design §2's iPad half: the list as a 320pt sidebar, beside the column that says what to do with
/// it.
///
/// **This is the only suite that photographs the two columns.** The sidebar's own two suites now
/// take the width from here, so all three agree about how much room the row has — 390 on the phone
/// and 320 on the iPad — and what they assert is the row while what this asserts is the room it is
/// in. The same render on the phone is the other half of the point: a split view in a compact width
/// collapses to its sidebar, and the baseline is what proves the iPad's shape costs the phone
/// nothing.
///
/// Rendered inside a `NavigationStack`, because that is where the composition root puts it and
/// because a split view nested in a stack is the one part of this composition no unit test can have
/// an opinion about.
///
/// **Serialised**, for the reason the sidebar screen's suite is: these await a load before they draw,
/// and a suspension on the main actor is where another rendering test can take the key window this
/// one is about to photograph.
@Suite("Worktree split screen", .serialized)
@MainActor
struct WorktreeSplitScreenSnapshotTests {

    @Test(arguments: SnapshotLayout.all)
    func `given a loaded Mac when the split screen is rendered then it matches its baseline`(
        layout: SnapshotLayout
    ) async {
        // given — loaded before rendering, so the raster is settled rather than a race between the
        // screen's own `.task` and the shutter.
        let model = aLoadableModel()
        await model.load()
        let diff = await aLoadedViewerModel(in: layout)

        // when - then
        assertScreenSnapshot(
            NavigationStack {
            WorktreeSplitScreen(model: model, onPairAgain: {}, settings: { EmptyView() }) { _, displayName, _, _, _ in
                    WorktreeDiffScreen(worktreeName: displayName, model: diff, onPairAgain: {})
                }
            },
            layout: layout,
            named: "split"
        )
    }

    @Test(arguments: [SnapshotLayout.iPadLight, .iPadDark])
    func selectedWorktreeDetail(layout: SnapshotLayout) async throws {
        // given
        let model = aLoadableModel()
        await model.load()
        let diff = await aLoadedViewerModel(of: Array(aChangeSetPartlyArrived.prefix(1)), in: layout)
        let chosen = try #require(aBusyMac.first).id

        // when - then
        assertScreenSnapshot(
            NavigationStack {
                WorktreeSplitScreen(
                    model: model,
                    initiallySelectedWorktree: chosen,
                    onPairAgain: {},
                    settings: { EmptyView() }
                ) { _, displayName, _, _, onBackToWorktrees in
                    WorktreeDiffScreen(
                        worktreeName: displayName, model: diff, onPairAgain: {}, onBackToWorktrees: onBackToWorktrees
                    )
                }
            },
            layout: layout,
            named: "selected-worktree-detail"
        )
    }

    /// Captures the worktree destination on the outer stack. The iPad UI test taps the sidebar
    /// and checks the selection-driven detail beside it.
    @Test(arguments: SnapshotLayout.all)
    func `given a worktree was chosen when the split screen is rendered then its screen is reached`(
        layout: SnapshotLayout
    ) async throws {
        // given
        let model = aLoadableModel()
        await model.load()
        let diff = await aLoadedViewerModel(in: layout)
        let chosen = try #require(aBusyMac.first).id

        // when - then
        assertScreenSnapshot(
            NavigationStack(path: .constant(NavigationPath([chosen]))) {
            WorktreeSplitScreen(model: model, onPairAgain: {}, settings: { EmptyView() }) { _, displayName, _, _, _ in
                    WorktreeDiffScreen(worktreeName: displayName, model: diff, onPairAgain: {})
                }
            },
            layout: layout,
            named: "split-with-a-worktree-chosen"
        )
    }

    /// **The fullest the navigation bar ever gets, and the one layout nothing else photographs.**
    ///
    /// Every other baseline of these screens renders them as the root of their own stack, so there is
    /// nothing to go back to and SwiftUI draws no chevron; the two that show the refresh spinner are
    /// among them. This is the combination a reader actually produces by pressing Back into a
    /// worktree they have already opened: the system's own leading chevron, the worktree's name and
    /// the spinner in the title slot, and *3 files* trailing — four things competing for 390pt.
    ///
    /// It is worth a picture because the title is the part that gives way. The spinner is drawn
    /// beside the name rather than in a slot of its own, so anything it costs comes out of the name,
    /// and the name is what says which worktree is being read.
    @Test(arguments: SnapshotLayout.all)
    func `given a chosen worktree being read again when the screen is rendered then the bar holds all of it`(
        layout: SnapshotLayout
    ) async throws {
        // given
        let model = aLoadableModel()
        await model.load()
        let (diff, refresh) = await aRefreshingViewerModel(in: layout)
        // A read still parked when this returns is a read the next suite renders against, and every
        // suite here shares one window.
        defer { refresh.cancel() }
        let chosen = try #require(aBusyMac.first).id

        // when - then
        assertScreenSnapshot(
            NavigationStack(path: .constant(NavigationPath([chosen]))) {
                WorktreeSplitScreen(model: model, onPairAgain: {}, settings: { EmptyView() }) { _, displayName, _, _, _ in
                    WorktreeDiffScreen(worktreeName: displayName, model: diff, onPairAgain: {})
                }
            },
            layout: layout,
            named: "split-with-a-worktree-being-read-again"
        )
    }

    /// **The word that appears when the screen and its destination are not reading the same list.**
    ///
    /// `displayName(of:)` falls back to *This worktree* whenever the chosen row is not in the state
    /// the model is holding, which is legitimately true for exactly one thing: an agent removes a
    /// checkout every day, so one can stop being in the list between the tap and the push. It was
    /// also, for a release, true of every tap on an iPad — the destination was resolving names
    /// against a model the composition root had just rebuilt and nothing had loaded, so this word
    /// was the title of every worktree there was.
    ///
    /// Photographed so that it is a state somebody chose rather than one nobody could see. What a
    /// picture still cannot say is which *instance* a screen is holding, so the fix for that is
    /// structural — the model is pinned — and this is the half that has a baseline.
    @Test(arguments: SnapshotLayout.all)
    func `given a worktree that is no longer listed when the split screen is rendered then it says so plainly`(
        layout: SnapshotLayout
    ) async {
        // given — a row read, tapped, and gone from the Mac by the time the push happened.
        let model = aLoadableModel()
        await model.load()
        let diff = await aLoadedViewerModel(in: layout)
        let removed = WorktreeID(rawValue: "w-an-agent-deleted-this-one")

        // when - then
        assertScreenSnapshot(
            NavigationStack(path: .constant(NavigationPath([removed]))) {
                WorktreeSplitScreen(model: model, onPairAgain: {}, settings: { EmptyView() }) { _, displayName, _, _, _ in
                    WorktreeDiffScreen(worktreeName: displayName, model: diff, onPairAgain: {})
                }
            },
            layout: layout,
            named: "split-with-a-worktree-that-is-gone"
        )
    }
}

// MARK: -

@MainActor
private func aLoadableModel() -> ClientWorktreesModel {
    ClientWorktreesModel(
        macName: aMacName,
        repository: FakeGranitaRepository(worktrees: aBusyMac, writeFailure: nil),
        preferences: FakeWorktreeListPreferences(mode: .groupedByProject, showsQuiet: false),
        copyingLogs: FakeDiagnosticLogsCopying(),
        announcing: FakeWorktreeReadAnnouncing(),
        now: { aFixedMoment }
    )
}
