import Foundation
import Synchronization

import ClientConnectionDomain
import ClientViewerDomain
import CoreDiffDomain
import CoreReviewDomain

/// A Mac that answers the two read routes the diff screen uses, and records what it was asked for.
///
/// **The requests are what most of this suite asserts.** `SPEC.md` §10's rule is about *which* files
/// are fetched and in what order, so a fake that only answered would leave the whole of it untested:
/// the assertion is the batch that left the phone, not the hunks that came back.
final class FakeGranitaRepository: GranitaRepository {

    /// Every batch of file identifiers asked for, in order. One entry per `/diffs` request, so a
    /// batch that should have been skipped is visible as an extra entry rather than as a count.
    var batchesAskedFor: [[FileID]] { batches.withLock { $0 } }

    /// Every mark written, in order, with the hash it was written against — which is the field the
    /// Mac refuses on, and therefore the one worth asserting rather than assuming.
    var viewedWrites: [ViewedWrite] { writes.withLock { $0 } }

    /// Every window of raw lines asked for, in order. The window is the whole of what the client
    /// decides about expansion, so it is the thing worth recording rather than the text.
    var windowsAskedFor: [LineWindow] { windows.withLock { $0 } }

    /// Every picture side asked for, in order. Which sides left the phone is the assertion — a file
    /// that has only just arrived must never have its committed side asked for at all.
    var imagesAskedFor: [ImageRead] { imageReads.withLock { $0 } }

    /// How many times the change set has been asked for. A count rather than a list, because every
    /// read asks the same question of the same worktree — what a test wants to know is whether a
    /// gesture produced one at all.
    var changeSetReads: Int { reads.withLock { $0 } }
    var updateSubscriptions: Int { subscriptions.withLock { $0 } }

    private let changeSet: Mutex<Result<WorktreeChanges, ApiFailure>>

    /// What the first read answers with, when the point of the test is what the second one does.
    private let refusesTheFirstRead: ApiFailure?

    private let reads = Mutex<Int>(0)
    private let subscriptions = Mutex<Int>(0)
    private let hunks: [FileID: [Hunk]]
    private let diffFailure: ApiFailure?
    private let viewedFailure: ApiFailure?
    private let linesAnswer: Result<FileLines, ApiFailure>
    private let highlightingSources: [DiffSide: String]

    /// A file the change set never named, answered alongside the ones that were asked for.
    ///
    /// Not a contrivance: the worktree moves while the phone reads it, so a batch asked for against
    /// one revision can be answered against the next.
    private let stranger: FileChange?

    /// Whether a batch waits to be let go, so a test can look at the screen *while* one is in flight.
    ///
    /// **The only way to assert anything about waiting.** Every other answer here is immediate, which
    /// means the screen a reader spends the wait looking at is a screen no test had ever seen — and
    /// the second word design §9 adds at ten seconds lives entirely inside that window.
    private let holds: Bool
    private let holdsLines: Bool
    private let holdsViewedWrites: Bool
    private let releasedLines = Mutex<Bool>(false)
    private let releasedViewedWrites = Mutex<Bool>(false)
    private let released = Mutex<Bool>(false)

    /// How many change-set reads answer immediately before the rest wait to be let go.
    ///
    /// **Separate from `holds`, because the two suspend different halves of the screen.** A held
    /// batch is a file in flight inside a list that has already arrived; a suspended change set is
    /// the list itself being fetched. Which read suspends is the whole parameter: `0` holds the
    /// first, so a test can assert on the loading screen, and `1` lets the first answer and holds
    /// the one after it, which is the refresh.
    private let readsAnsweringImmediately: Int
    private let suspendedReadRelease = Mutex<Result<Void, ApiFailure>?>(nil)

    /// What each picture side answers with, or a refusal for the whole of them.
    private let imageAnswer: Result<Data, ApiFailure>

    /// How many picture reads answer before the rest refuse, so one card can fail beside one that
    /// did not — which is the state the per-frame control exists for.
    private let imagesAnsweringBeforeRefusing: Int

    /// What this Mac holds for the shape of every exported review.
    private let settings: Mutex<Result<ReviewSettings, ApiFailure>>
    private let knownSettings = Mutex<ReviewSettings?>(nil)
    private let liveUpdates: [WorktreeUpdate]

    private let batches = Mutex<[[FileID]]>([])
    private let writes = Mutex<[ViewedWrite]>([])
    private let windows = Mutex<[LineWindow]>([])
    private let imageReads = Mutex<[ImageRead]>([])

    init(
        changeSet: Result<WorktreeChanges, ApiFailure>,
        hunks: [FileID: [Hunk]] = [:],
        diffFailure: ApiFailure? = nil,
        viewedFailure: ApiFailure? = nil,
        linesAnswer: Result<FileLines, ApiFailure> = .failure(.fileGone),
        highlightingSources: [DiffSide: String] = [:],
        imageAnswer: Result<Data, ApiFailure> = .success(Data([0x89, 0x50, 0x4E, 0x47])),
        imagesAnsweringBeforeRefusing: Int = .max,
        refusesTheFirstRead: ApiFailure? = nil,
        holdingDiffs holds: Bool = false,
        holdingLines: Bool = false,
        holdingViewedWrites: Bool = false,
        suspendingReadsAfter readsAnsweringImmediately: Int = .max,
        alsoAnswering stranger: FileChange? = nil,
        holdingSettings settings: ReviewSettings = .unset,
        liveUpdates: [WorktreeUpdate] = []
    ) {
        self.settings = Mutex(.success(settings))
        self.liveUpdates = liveUpdates
        self.readsAnsweringImmediately = readsAnsweringImmediately
        self.changeSet = Mutex(changeSet)
        self.hunks = hunks
        self.diffFailure = diffFailure
        self.viewedFailure = viewedFailure
        self.linesAnswer = linesAnswer
        self.highlightingSources = highlightingSources
        self.imageAnswer = imageAnswer
        self.imagesAnsweringBeforeRefusing = imagesAnsweringBeforeRefusing
        self.refusesTheFirstRead = refusesTheFirstRead
        self.holds = holds
        holdsLines = holdingLines
        holdsViewedWrites = holdingViewedWrites
        self.stranger = stranger
    }

    /// Lets a held batch answer.
    func releaseDiffs() {
        released.withLock { $0 = true }
    }

    func suspendDiffs() {
        released.withLock { $0 = false }
    }

    func releaseLines() {
        releasedLines.withLock { $0 = true }
    }

    func releaseViewedWrites() {
        releasedViewedWrites.withLock { $0 = true }
    }

    func replaceChanges(_ changes: WorktreeChanges) {
        changeSet.withLock { $0 = .success(changes) }
    }

    func refuseChanges(with failure: ApiFailure) {
        changeSet.withLock { $0 = .failure(failure) }
    }

    func refuseReviewSettings(with failure: ApiFailure) {
        settings.withLock { $0 = .failure(failure) }
    }

    /// Lets suspended change-set reads answer, optionally refusing only the oldest one.
    func releaseSuspendedRead(with answer: Result<Void, ApiFailure> = .success(())) {
        suspendedReadRelease.withLock { $0 = answer }
    }

    /// Returns once `count` change-set reads have been asked for, so a test can assert on a screen
    /// with one of them still in flight rather than on the one it settles into.
    func waitUntilReadStarted(count: Int) async {
        while reads.withLock({ $0 }) < count {
            await Task.yield()
        }
    }

    /// **Refuses the first read and answers afterwards when asked to**, which is the only way to put
    /// one model through a failure and then a retry — and the retry is what a reader presses when a
    /// screen has gone wrong, so it is the path worth holding to its behaviour.
    func changes(in worktree: WorktreeID) async throws(ApiFailure) -> WorktreeChanges {
        let ordinal = reads.withLock { count in
            count += 1
            return count
        }
        if let refusesTheFirstRead, ordinal == 1 {
            throw refusesTheFirstRead
        }
        while ordinal > readsAnsweringImmediately, suspendedReadRelease.withLock({ $0 }) == nil {
            await Task.yield()
        }
        if ordinal - 1 == readsAnsweringImmediately, let release = suspendedReadRelease.withLock({ $0 }) {
            try release.get()
        }
        return try changeSet.withLock { $0 }.get()
    }

    func diffs(
        of files: [FileID],
        in worktree: WorktreeID,
        contextLines: Int
    ) async throws(ApiFailure) -> [FileDiff] {
        batches.withLock { $0.append(files) }
        while holds, released.withLock({ $0 }) == false {
            await Task.yield()
        }
        if let diffFailure { throw diffFailure }
        guard case .success(let changes) = changeSet.withLock({ $0 }) else { return [] }
        let asked = files.compactMap { file in
            changes.files.first { $0.id == file }
        }
        return (asked + [stranger].compactMap { $0 }).map { change in
            FileDiff(
                file: change,
                hunks: hunks[change.id] ?? [],
                oldLineCount: change.estimatedLineCount,
                newLineCount: change.estimatedLineCount,
                isTruncated: false,
                truncationReason: nil,
                oldHighlightingSource: highlightingSources[.old],
                newHighlightingSource: highlightingSources[.new]
            )
        }
    }

    func lines(
        of file: FileID,
        in worktree: WorktreeID,
        side: DiffSide,
        start: Int,
        count: Int
    ) async throws(ApiFailure) -> FileLines {
        windows.withLock { $0.append(LineWindow(side: side, start: start, count: count)) }
        while holdsLines, releasedLines.withLock({ $0 }) == false { await Task.yield() }
        return try linesAnswer.get()
    }

    func image(
        of file: FileID,
        in worktree: WorktreeID,
        side: DiffSide
    ) async throws(ApiFailure) -> Data {
        let ordinal = imageReads.withLock { reads in
            reads.append(ImageRead(file: file, side: side))
            return reads.count
        }
        guard ordinal <= imagesAnsweringBeforeRefusing else { throw .gitFailure(message: "git exited 128") }
        // The bytes are distinguished by the side so a test can tell which one a card is drawing,
        // which is the whole question the hold gesture asks.
        return try imageAnswer.get() + Data([side == .old ? 0x01 : 0x02])
    }

    // MARK: - Not reached from the diff screen

    func projects() async throws(ApiFailure) -> [Project] { [] }

    func updates() async -> AsyncStream<WorktreeUpdate> {
        subscriptions.withLock { $0 += 1 }
        return AsyncStream { continuation in
            for update in liveUpdates { continuation.yield(update) }
            continuation.finish()
        }
    }

    func worktrees(inProject project: ProjectID?) async throws(ApiFailure) -> [Worktree] { [] }

    func update(_ worktree: WorktreeID, with patch: WorktreePatch) async throws(ApiFailure) -> Worktree {
        throw .worktreeGone
    }

    func delete(_ worktree: WorktreeID) async throws(ApiFailure) {
        throw .worktreeGone
    }

    func markViewed(
        _ viewed: Bool,
        file: FileID,
        contentHash: String,
        in worktree: WorktreeID
    ) async throws(ApiFailure) {
        writes.withLock { $0.append(ViewedWrite(isViewed: viewed, file: file, contentHash: contentHash)) }
        while holdsViewedWrites, releasedViewedWrites.withLock({ $0 }) == false { await Task.yield() }
        if let viewedFailure { throw viewedFailure }
    }

    var cachedReviewSettings: ReviewSettings? { knownSettings.withLock { $0 } }

    func reviewSettings() async throws(ApiFailure) -> ReviewSettings {
        let answer = try settings.withLock { $0 }.get()
        knownSettings.withLock { $0 = answer }
        return answer
    }

    // The review goes through `ReviewCommentStore` rather than through the model's repository, and
    // the settings are only ever written from the settings screen, so these exist for conformance.
    func review(in worktree: WorktreeID) async throws(ApiFailure) -> [ReviewComment] { [] }
    func putReview(_ comments: [ReviewComment], in worktree: WorktreeID) async throws(ApiFailure) {}
    func updateReviewSettings(
        _ patch: ReviewSettingsPatch
    ) async throws(ApiFailure) -> ReviewSettings { .unset }
}

// MARK: -

/// One mark, as it left the phone.
struct ViewedWrite: Hashable, Sendable {

    let isViewed: Bool
    let file: FileID
    let contentHash: String
}

/// One picture side, as it left the phone.
struct ImageRead: Hashable, Sendable {

    let file: FileID
    let side: DiffSide
}
