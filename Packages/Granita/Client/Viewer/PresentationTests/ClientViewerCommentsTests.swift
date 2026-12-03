import Testing

import ClientConnectionDomain
import ClientViewerDomain
import CoreDiffDomain
import CoreReviewDomain

@testable import ClientViewerPresentation

/// The review half of the viewer's model: what the reader wrote down, where it is kept, and the one
/// piece of text it becomes.
///
/// The rules themselves are asserted a layer down, over pure functions — `CommentSelection` decides
/// what a pair of ends covers and `ReviewFeedback` decides how it reads. What is left here is
/// whether the model spends them correctly: against a file whose diff is in hand, in the scroll's
/// order, written through to the store on every change, and refusing rather than silently dropping
/// a comment it cannot attach.
@Suite("Client viewer comments")
@MainActor
struct ClientViewerCommentsTests {

    @Test
    func `given review settings already loaded when a later settings read is refused then the chosen values stay`() async {
        // given
        let settings = ReviewSettings(openingLine: "Keep this review opening.", identifier: .numbers)
        let scenario = Scenario(settings: settings)
        await scenario.sut.loadReviewSettings()
        scenario.repository.refuseReviewSettings(with: .unreachable(diagnostic: "settings unavailable"))

        // when
        await scenario.sut.loadReviewSettings()

        // then
        #expect(scenario.sut.reviewSettings == settings)
    }

    @Test(.timeLimit(.minutes(1)))
    func `given initial review reconciliation is suspended when pairing is revoked then its late completion cannot publish content`() async throws {
        // given
        let scenario = Scenario(loadReviewsAtStart: true)
        scenario.store.holdsReconciliation = true
        let reading = Task { await scenario.sut.load() }
        defer {
            scenario.store.releaseReconciliation()
            reading.cancel()
        }
        try #require(await scenario.store.waitUntilReconciliationStarts())

        // when
        await scenario.sut.receive(.failed(.unauthorized))
        scenario.store.releaseReconciliation()
        await reading.value

        // then
        #expect(scenario.sut.state == .failed(.unauthorized))
    }

    @Test
    func `given no comment selection when the composer asks for its anchor then its label is empty`() {
        // given
        let scenario = Scenario()

        // when - then
        #expect(scenario.sut.composerAnchorLabel.isEmpty)
    }

    @Test
    func `given mutually exclusive viewer sheets when SwiftUI identifies them then every destination has a distinct identity`() {
        // given
        let destinations: [ViewerSheet] = [.selector, .composer, .review]

        // when
        let identities = Set(destinations.map(\.id))

        // then
        #expect(identities.count == 3)
    }

    // MARK: - Writing one down

    @Test
    func `given a file whose diff arrived when a comment is written then it is held and stored`() async {
        // given
        let scenario = Scenario()
        await scenario.load()

        // when
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "This wants a name."
        )

        // then — held for the screen and written through in the same gesture, because a review lost
        // to a phone call is an afternoon lost.
        #expect(scenario.sut.comments.map(\.text) == ["This wants a name."])
        #expect(scenario.store.saved.map(\.text) == ["This wants a name."])
    }

    @Test
    func `given a comment on a run of lines when it is written then it carries the path and the span`() async {
        // given
        let scenario = Scenario()
        await scenario.load()

        // when
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: 1, newNumber: 1),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "Pull this out."
        )

        // then
        #expect(scenario.sut.comments.first?.path == "Sources/File0.swift")
        #expect(scenario.sut.comments.first?.lines == CommentedLines(side: .new, first: 1, last: 2))
    }

    @Test
    func `given a comment on a run when a second is written on the same run then it replaces the first`() async {
        // given — the reader tapped a commented line again, which is how a comment is edited. A
        // review is a note for an agent rather than a thread, so two notes on one span would be one
        // thing to read written twice.
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "First thought."
        )

        // when
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "Second thought."
        )

        // then
        #expect(scenario.sut.comments.map(\.text) == ["Second thought."])
    }

    @Test
    func `given comments written out of order when they are read back then they follow the scroll`() async {
        // given
        let scenario = Scenario()
        await scenario.load()

        // when — the second file first, which is how a reader who scrolls back works.
        scenario.sut.comment(
            on: FileID(rawValue: "file-1"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "Second file."
        )
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "First file."
        )

        // then — the list on screen and the document that gets copied are one order, decided once.
        #expect(scenario.sut.comments.map(\.text) == ["First file.", "Second file."])
        #expect(scenario.store.saved.map(\.text) == ["First file.", "Second file."])
    }

    // MARK: - The comment that cannot be attached

    @Test
    func `given lines that are not in the diff when a comment is written then the reader is told`() async {
        // given — the ends address rows the screen drew, so reaching this means the diff moved under
        // an open composer. Rare, and answered rather than swallowed: a paragraph typed and lost
        // without a word is the worst version of a control that did nothing.
        let scenario = Scenario()
        await scenario.load()

        // when
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 900),
            to: DiffLinePosition(oldNumber: nil, newNumber: 901),
            saying: "Nowhere to put this."
        )

        // then
        #expect(scenario.sut.commentFailure)
        #expect(scenario.sut.comments.isEmpty)
    }

    @Test
    func `given a file whose diff has not arrived when a comment is written then the reader is told`() async {
        // given — nothing on screen to have tapped, since a file that is awaiting has drawn no rows.
        let scenario = Scenario()
        await scenario.load()

        // when — the eighth file, which is beyond the first batch.
        scenario.sut.comment(
            on: FileID(rawValue: "file-7"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "Nowhere to put this either."
        )

        // then
        #expect(scenario.sut.commentFailure)
        #expect(scenario.sut.comments.isEmpty)
    }

    @Test
    func `given the reader was told when the refusal is dismissed then it goes`() async {
        // given
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 900),
            to: DiffLinePosition(oldNumber: nil, newNumber: 900),
            saying: "Nowhere."
        )

        // when
        scenario.sut.dismissCommentFailure()

        // then
        #expect(scenario.sut.commentFailure == false)
    }

    // MARK: - Taking them back

    @Test
    func `given two comments when one is removed then the other stays and the store agrees`() async {
        // given
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "Keep me."
        )
        scenario.sut.comment(
            on: FileID(rawValue: "file-1"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "Drop me."
        )

        // when
        guard let dropped = scenario.sut.comments.first(where: { $0.text == "Drop me." })?.anchor else {
            Issue.record("the comment that was just written has to be findable")
            return
        }
        scenario.sut.removeComment(dropped)

        // then
        #expect(scenario.sut.comments.map(\.text) == ["Keep me."])
        #expect(scenario.store.saved.map(\.text) == ["Keep me."])
    }

    @Test
    func `given a review when it is cleared then nothing is left anywhere`() async {
        // given — this is the gesture the screen offers after the document has been copied, and the
        // pasteboard is the only other copy there is.
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "Sent already."
        )

        // when
        scenario.sut.clearComments()

        // then
        #expect(scenario.sut.comments.isEmpty)
        #expect(scenario.store.saved.isEmpty)
    }

    // MARK: - What was left from last time

    @Test
    func `given a review was written before when the model is built then it is already holding it`() {
        // given - when — before any read, because a review outlives the change set that produced it
        // and a phone is backgrounded mid-review far more often than a Mac refuses a request.
        let scenario = Scenario(holding: [aStoredComment(on: "file-1", at: 9, saying: "From yesterday.")])

        // then
        #expect(scenario.sut.comments.map(\.text) == ["From yesterday."])
    }

    @Test
    func `given a stored review out of order when the change set arrives then it is put in the scroll's order`() async {
        // given — the store keeps what it was handed, and what it was handed came from a change set
        // whose order the model has not read yet.
        let scenario = Scenario(holding: [
            aStoredComment(on: "file-2", at: 9, saying: "Third."),
            aStoredComment(on: "file-0", at: 4, saying: "First.")
        ])

        // when
        await scenario.load()

        // then
        #expect(scenario.sut.comments.map(\.text) == ["First.", "Third."])
    }

    // MARK: - The document

    @Test
    func `given a review and a note when the feedback is asked for then both are in it`() async {
        // given
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "This wants a name."
        )

        // when
        let document = scenario.sut.feedback(note: "Two small things.")

        // then
        #expect(document == """
            Review of uncommitted changes

            Two small things.

            ---

            A. Sources/File0.swift:2
            ```swift
            let question = 6 * 9
            ```
            This wants a name.
            """)
    }

    @Test
    func `given the note was skipped when the feedback is asked for then nothing stands in for it`() async {
        // given
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "One thing."
        )

        // when
        let document = scenario.sut.feedback(note: nil)

        // then
        #expect(document.contains("Review of uncommitted changes\n\n---\n\nA. Sources/File0.swift:2"))
    }

    @Test
    func `given the Mac holds an opening line when the review settings are loaded then the feedback begins with it`() async {
        // given — what the reader saved in Settings, which the copy ignored for as long as nothing
        // asked the Mac for it.
        let scenario = Scenario(settings: ReviewSettings(openingLine: "Please address these.", identifier: .numbers))
        await scenario.load()
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "One thing."
        )

        // when
        await scenario.sut.loadReviewSettings()

        // then
        #expect(scenario.sut.feedback(note: nil).hasPrefix("Please address these.\n\n---\n\n1. Sources/File0.swift:2"))
    }

    @Test
    func `given Settings has read the opening line when a review is copied before its refresh then the copy uses that line`() async throws {
        // given
        let scenario = Scenario(settings: ReviewSettings(openingLine: "Please address these.", identifier: .letters))
        _ = try await scenario.repository.reviewSettings()
        await scenario.load()
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: DiffLinePosition(oldNumber: nil, newNumber: 2),
            to: DiffLinePosition(oldNumber: nil, newNumber: 2),
            saying: "One thing."
        )

        // when
        scenario.sut.showReview()
        scenario.sut.copyReview()

        // then
        #expect(scenario.pasteboard.copied?.hasPrefix("Please address these.\n\n---\n\nA. Sources/File0.swift:2") == true)
    }

    // MARK: - The Mac's copy

    @Test
    func `given the local Mac holds durable comments when its initial diff loads then those comments appear without opening Review`() async {
        // given
        let comment = aStoredComment(on: "file-0", at: 2, saying: "Already saved on this Mac.")
        let scenario = Scenario(loadReviewsAtStart: true)
        scenario.store.onTheMac = [comment]

        // when
        await scenario.sut.load()

        // then
        #expect(scenario.sut.comments == [comment])
        #expect(scenario.sut.sheet == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func `given a review read is suspended when a comment is removed then its older result cannot restore the comment`() async throws {
        // given
        let comment = aStoredComment(on: "file-0", at: 2, saying: "Remove this while the Mac is answering.")
        let scenario = Scenario(holding: [comment])
        await scenario.load()
        scenario.store.holdsReconciliation = true

        // when
        let reading = Task { await scenario.sut.syncReview() }
        defer {
            scenario.store.releaseReconciliation()
            reading.cancel()
        }
        try #require(await scenario.store.waitUntilReconciliationStarts())
        scenario.sut.removeComment(comment.anchor)
        scenario.store.releaseReconciliation()
        await reading.value
        await scenario.store.waitUntilPushed(count: 1)

        // then
        #expect(scenario.sut.comments.isEmpty)
        #expect(scenario.store.saved.isEmpty)
        #expect(scenario.store.pushed.last == [])
    }

    @Test
    func `given a newly saved comment when the review opens immediately then its push completes before reconciliation`() async {
        // given
        let scenario = Scenario()
        await scenario.load()

        // when
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: anAddition,
            to: anAddition,
            saying: "Keep this freshly saved comment."
        )
        await scenario.sut.syncReview()

        // then
        #expect(scenario.store.invocations.prefix(2) == [.push, .reconcile])
    }

    @Test
    func `given the Mac holds a comment this phone lacks when the review syncs then both are in the review`() async {
        // given
        let scenario = Scenario(holding: [aStoredComment(on: "file-0", at: 2, saying: "Mine.")])
        scenario.store.onTheMac = [aStoredComment(on: "file-1", at: 2, saying: "From the iPad.")]
        await scenario.load()

        // when
        await scenario.sut.syncReview()

        // then
        #expect(scenario.sut.comments.map(\.text) == ["Mine.", "From the iPad."])
    }

    @Test
    func `given the Mac is unreachable when the review syncs then the whole merged review is offered and reported pending`() async {
        // given
        let scenario = Scenario(holding: [aStoredComment(on: "file-0", at: 2, saying: "Mine.")])
        scenario.store.onTheMac = [aStoredComment(on: "file-1", at: 2, saying: "From the iPad.")]
        scenario.store.pushAnswers = .pending(count: 2, of: 2)
        await scenario.load()

        // when
        await scenario.sut.syncReview()

        // then
        #expect(scenario.store.pushed.map { $0.map(\.text) } == [["Mine.", "From the iPad."]])
        #expect(scenario.sut.reviewSync == .pending(count: 2, of: 2))
    }

    @Test(.timeLimit(.minutes(1)))
    func `given a diff on screen when a comment is written then the review is offered to the Mac`() async {
        // given
        let scenario = Scenario()
        await scenario.load()

        // when
        scenario.sut.comment(
            on: FileID(rawValue: "file-0"),
            from: anAddition,
            to: anAddition,
            saying: "This wants a name."
        )
        await scenario.store.waitUntilPushed(count: 1)

        // then
        #expect(scenario.store.pushed.map { $0.map(\.text) } == [["This wants a name."]])
    }

    @Test(.timeLimit(.minutes(1)))
    func `given a copied review when it is cleared then the Mac is offered an empty one`() async {
        // given — the flow Davide runs: copy, paste, clear. Without this push the Mac kept the
        // review, and the next open's union put every comment back.
        let scenario = Scenario(holding: [aStoredComment(on: "file-0", at: 2, saying: "Done now.")])
        await scenario.load()
        scenario.sut.copyReview()

        // when
        scenario.sut.clearComments()
        await scenario.store.waitUntilPushed(count: 1)

        // then
        #expect(scenario.store.pushed == [[]])
    }

    @Test(.timeLimit(.minutes(1)))
    func `given a push still on its way when a second change is made then the second waits for it`() async {
        // given — two pushes racing could land the older review last, and the Mac would keep it.
        let scenario = Scenario(holding: [aStoredComment(on: "file-0", at: 2, saying: "First.")])
        scenario.store.holdsPushes = true
        await scenario.load()
        scenario.sut.removeComment(aStoredComment(on: "file-0", at: 2, saying: "First.").anchor)
        await scenario.store.waitUntilPushed(count: 1)

        // when
        scenario.sut.comment(on: FileID(rawValue: "file-0"), from: anAddition, to: anAddition, saying: "Second.")
        for _ in 0..<10 {
            await Task.yield()
        }

        // then — nothing more has left while the first is held, and releasing it sends the second.
        #expect(scenario.store.pushed.count == 1)
        scenario.store.releasePushes()
        await scenario.store.waitUntilPushed(count: 2)
        #expect(scenario.store.pushed.map { $0.map(\.text) } == [[], ["Second."]])
    }

    // MARK: - The gesture, and what it opens

    @Test
    func `given no review has loaded when dragging a gutter row then no selection or sheet opens`() {
        // given
        let scenario = Scenario()

        // when
        scenario.sut.draggedGutter(to: anAddition, in: FileID(rawValue: "file-0"))

        // then
        #expect(scenario.sut.draft == .idle)
        #expect(scenario.sut.sheet == nil)
    }

    @Test
    func `given no review has loaded when a gutter drag finishes then no selection or sheet opens`() {
        // given
        let scenario = Scenario()

        // when
        scenario.sut.finishedDraggingGutter()

        // then
        #expect(scenario.sut.draft == .idle)
        #expect(scenario.sut.sheet == nil)
    }

    @Test
    func `given a held row when dragging to another and releasing then the composer opens on that range`() async {
        // given
        let scenario = Scenario()
        await scenario.load()
        let file = FileID(rawValue: "file-0")
        scenario.sut.longPressedGutter(aContextRow, in: file)

        // when
        scenario.sut.draggedGutter(to: anAddition, in: file)
        #expect(scenario.sut.sheet == nil)
        #expect(scenario.sut.draft.held == PendingComment(file: file, from: aContextRow, to: anAddition))
        scenario.sut.finishedDraggingGutter()

        // then
        #expect(scenario.sut.sheet == .composer)
        #expect(scenario.sut.composerAnchorLabel == "File0.swift:1-2")
        #expect(scenario.sut.composerExcerpt == [
            ExcerptLine(number: 1, text: "let answer = 42"),
            ExcerptLine(number: 2, text: "let question = 6 * 9")
        ])
    }

    @Test
    func `given a diff on screen when the gutter is tapped then the composer opens on that row`() async {
        // given
        let scenario = Scenario()
        await scenario.load()

        // when
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))

        // then
        #expect(scenario.sut.sheet == .composer)
        #expect(scenario.sut.composerAnchorLabel == "File0.swift:2")
        // The figure comes with the code, because a reader who aimed one row off recognises the
        // number rather than the text.
        #expect(scenario.sut.composerExcerpt == [ExcerptLine(number: 2, text: "let question = 6 * 9")])
        #expect(scenario.sut.composerText.isEmpty)
        #expect(scenario.sut.editingComment == nil)
    }

    @Test
    func `given the file list is up when the gutter is tapped then the composer replaces it`() async {
        // given — design §7.2: one is a list of places to go and the other is a keyboard, so they are
        // mutually exclusive. There is one sheet, which is what makes that a type rather than a rule.
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.showSelector(true)

        // when
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))

        // then
        #expect(scenario.sut.sheet == .composer)
    }

    @Test
    func `given a row is long pressed when the screen is read then it is held and no sheet is up`() async {
        // given — what the reader has done is pick one end. The bar over the diff is what says so.
        let scenario = Scenario()
        await scenario.load()

        // when
        scenario.sut.longPressedGutter(aContextRow, in: FileID(rawValue: "file-0"))

        // then
        #expect(scenario.sut.sheet == nil)
        #expect(scenario.sut.draft.heldEnd == aContextRow)
        #expect(scenario.sut.heldRowLabel == "File0.swift:1")
    }

    @Test
    func `given a row is held when a second is tapped then the composer opens on the run`() async {
        // given
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.longPressedGutter(aContextRow, in: FileID(rawValue: "file-0"))

        // when
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))

        // then
        #expect(scenario.sut.composerAnchorLabel == "File0.swift:1-2")
        #expect(scenario.sut.composerExcerpt == [
            ExcerptLine(number: 1, text: "let answer = 42"),
            ExcerptLine(number: 2, text: "let question = 6 * 9")
        ])
    }

    @Test
    func `given the composer is open when the gutter behind it is tapped then what was typed stands`() async {
        // given — **reachable, which is why this is a test rather than a comment.** The composer's
        // own detent enables background interaction so the reader can scroll the diff behind it and
        // check the caller they are about to complain about; that also means a thumb can land on the
        // gutter while the sheet is up. Before this guard, such a tap left the composer open on the
        // same rows and emptied the field — three sentences gone, and nothing to say why.
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))
        scenario.sut.composerText = "Three sentences about this line."

        // when
        scenario.sut.tappedGutter(aContextRow, in: FileID(rawValue: "file-0"))

        // then — the run does not move and the words do not go.
        #expect(scenario.sut.composerText == "Three sentences about this line.")
        #expect(scenario.sut.composerAnchorLabel == "File0.swift:2")
    }

    @Test
    func `given the composer is open when the file list is asked for instead then the run is let go`() async {
        // given — **the toolbar is live behind the composer's detent**, so *12 files* and the review
        // chip can each replace the composer without going through the sheet's own dismissal. Before
        // this, the run stayed composing with no composer over it: a square-capped rail in the
        // gutter, no instruction bar, and every further gutter gesture a no-op for the life of the
        // screen, because a composing draft ignores them all.
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))

        // when
        scenario.sut.showSelector(true)

        // then
        #expect(scenario.sut.draft == .idle)
        #expect(scenario.sut.sheet == .selector)
    }

    @Test
    func `given the composer is open when the review is asked for instead then the run is let go`() async {
        // given
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))

        // when
        scenario.sut.showReview()

        // then
        #expect(scenario.sut.draft == .idle)
        #expect(scenario.sut.sheet == .review)
    }

    @Test
    func `given a file with no diff in hand when its gutter is tapped then the composer has nothing to quote`() async {
        // given — **unreachable from the screen and reachable through the model**, which is the shape
        // this repository answers rather than assumes away: a file still on its way draws no rows, so
        // there is no gutter to touch — but nothing in `tappedGutter` asks, and every accessor the
        // composer reads has to have an answer for it.
        let scenario = Scenario()
        await scenario.load()

        // when — the eighth file, which the batch of five never reached.
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-7"))

        // then — an empty composer rather than a wrong one, and Save refuses with the alert the
        // screen puts up.
        #expect(scenario.sut.composerExcerpt.isEmpty)
        #expect(scenario.sut.composerAnchorLabel.isEmpty)
        #expect(scenario.sut.heldRowLabel.isEmpty)
        #expect(scenario.sut.editingComment == nil)

        // and when
        scenario.sut.composerText = "Against a file that has not arrived."
        scenario.sut.saveComment()

        // then
        #expect(scenario.sut.comments.isEmpty)
        #expect(scenario.sut.commentFailure)
    }

    @Test
    func `given a row is held when the draft is cancelled then nothing is held and no sheet opens`() async {
        // given — the instruction bar's Cancel, which is the escape hatch a held row needs.
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.longPressedGutter(aContextRow, in: FileID(rawValue: "file-0"))

        // when
        scenario.sut.cancelDraft()

        // then
        #expect(scenario.sut.draft == .idle)
        #expect(scenario.sut.sheet == nil)
    }

    @Test
    func `given the composer is open when the sheet is dismissed then the run is let go`() async {
        // given — a sheet dragged away rather than cancelled would otherwise leave a run picked out
        // with nothing on screen saying so, and the next tap would extend a selection the reader had
        // already abandoned.
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))

        // when
        scenario.sut.dismissSheet()

        // then
        #expect(scenario.sut.draft == .idle)
        #expect(scenario.sut.sheet == nil)
    }

    // MARK: - Writing through the composer

    @Test
    func `given the composer is open when it is saved then the comment is written and the sheet goes`() async {
        // given
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))
        scenario.sut.composerText = "This wants a name."

        // when
        scenario.sut.saveComment()

        // then
        #expect(scenario.sut.comments.map(\.text) == ["This wants a name."])
        #expect(scenario.store.saved.map(\.text) == ["This wants a name."])
        #expect(scenario.sut.sheet == nil)
        #expect(scenario.sut.draft == .idle)
    }

    @Test
    func `given the composer is empty when it is saved then nothing is written`() async {
        // given — a reader who opened it and thought better of it. A comment with no words is a rail
        // in the gutter and a line in the document saying nothing.
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))
        scenario.sut.composerText = "   \n "

        // when
        scenario.sut.saveComment()

        // then
        #expect(scenario.sut.comments.isEmpty)
        #expect(scenario.sut.sheet == nil)
    }

    @Test
    func `given a commented row when it is tapped again then the composer holds what was written`() async {
        // given — design §7.1: a single tap on a rail opens that comment for editing. No long press,
        // no menu.
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))
        scenario.sut.composerText = "First thought."
        scenario.sut.saveComment()

        // when
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))

        // then
        #expect(scenario.sut.composerText == "First thought.")
        #expect(scenario.sut.editingComment?.text == "First thought.")
    }

    @Test
    func `given a run held upwards when it is saved then it is the same comment as one held downwards`() async {
        // given — the ends are recorded in the order the reader's thumb touched them and ordered
        // against the diff, which is what stops one run becoming two comments.
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.longPressedGutter(anAddition, in: FileID(rawValue: "file-0"))
        scenario.sut.tappedGutter(aContextRow, in: FileID(rawValue: "file-0"))
        scenario.sut.composerText = "Upwards."
        scenario.sut.saveComment()

        // when — the same run, picked out the other way round.
        scenario.sut.longPressedGutter(aContextRow, in: FileID(rawValue: "file-0"))
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))
        scenario.sut.composerText = "Downwards."
        scenario.sut.saveComment()

        // then — one comment, edited.
        #expect(scenario.sut.comments.map(\.text) == ["Downwards."])
    }

    @Test
    func `given a comment is open in the composer when it is deleted then it goes`() async {
        // given
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))
        scenario.sut.composerText = "Never mind."
        scenario.sut.saveComment()
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))

        // when
        scenario.sut.deleteComposedComment()

        // then
        #expect(scenario.sut.comments.isEmpty)
        #expect(scenario.sut.sheet == nil)
    }

    @Test
    func `given a new comment when delete is reached for then there is nothing to delete`() async {
        // given — the composer draws no Delete row for a comment that does not exist yet, so this is
        // unreachable from the screen. Answered rather than assumed.
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))

        // when
        scenario.sut.deleteComposedComment()

        // then
        #expect(scenario.sut.sheet == .composer)
    }

    @Test
    func `given nothing is being composed when a save is attempted then nothing happens`() async {
        // given — unreachable while no sheet is up, and answered because `saveComment` is public.
        let scenario = Scenario()
        await scenario.load()

        // when
        scenario.sut.saveComment()

        // then
        #expect(scenario.sut.comments.isEmpty)
    }

    // MARK: - The review, the copy, and the clear

    @Test
    func `given the review is open when the text is asked for then it is shown and can be hidden`() async {
        // given — **on the model rather than in the sheet**, which is what makes it a control this
        // repository can ask about: a `@State` inside the view is a state no baseline can set, so the
        // branch that draws the document was reached by nothing at all.
        let scenario = Scenario()
        await scenario.load()

        // when
        scenario.sut.showDocument(true)

        // then
        #expect(scenario.sut.isShowingDocument)

        // and when
        scenario.sut.showDocument(false)

        // then
        #expect(scenario.sut.isShowingDocument == false)
    }

    @Test
    func `given comments exist when the review is opened then that is the sheet`() async {
        // given
        let scenario = Scenario()
        await scenario.load()

        // when
        scenario.sut.showReview()

        // then
        #expect(scenario.sut.sheet == .review)
    }

    @Test
    func `given a review when it is copied then the document reaches the pasteboard`() async {
        // given
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))
        scenario.sut.composerText = "This wants a name."
        scenario.sut.saveComment()
        scenario.sut.noteDraft = "Two small things."

        // when
        scenario.sut.copyReview()

        // then — **a literal rather than `sut.feedback(...)`.** Asserting against the model's own
        // call runs `ReviewFeedback.document` on both sides of the comparison, so deleting the
        // heading, the path line, the label or the fence would change them together and leave this
        // green: a test that mirrors the mapper instead of catching it.
        #expect(scenario.pasteboard.copied == """
            Review of uncommitted changes

            Two small things.

            ---

            A. Sources/File0.swift:2
            ```swift
            let question = 6 * 9
            ```
            This wants a name.
            """)
    }

    @Test
    func `given a review that has not been copied when the screen asks then clearing is not offered`() async {
        // given — design §7.6's sequencing, and it is a safety property: the pasteboard is the only
        // other copy there is, so a control that could destroy the review before it had been pasted
        // can destroy an afternoon.
        let scenario = Scenario()
        await scenario.load()

        // when - then
        #expect(scenario.sut.hasCopied == false)
    }

    @Test
    func `given a review that was copied when it is cleared then the screen goes back to a first run`() async {
        // given
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.tappedGutter(anAddition, in: FileID(rawValue: "file-0"))
        scenario.sut.composerText = "Sent already."
        scenario.sut.saveComment()
        scenario.sut.noteDraft = "And a note."
        scenario.sut.showReview()
        scenario.sut.copyReview()

        // when
        scenario.sut.clearComments()

        // then
        #expect(scenario.sut.comments.isEmpty)
        #expect(scenario.store.saved.isEmpty)
        #expect(scenario.sut.noteDraft.isEmpty)
        #expect(scenario.sut.hasCopied == false)
        #expect(scenario.sut.sheet == nil)
    }

    // MARK: - The note, and its two answers

    @Test
    func `given the note is skipped when the screen asks then it says so and the document does not`() async {
        // given
        let scenario = Scenario()
        await scenario.load()

        // when
        scenario.sut.skipNote()

        // then — said on screen, because *Skip* has no other evidence; and absent from the document,
        // because an agent reading a placeholder treats it as an instruction to find one.
        #expect(scenario.sut.hasSkippedNote)
        #expect(scenario.sut.feedback(note: scenario.sut.noteDraft).contains("Skipped") == false)
    }

    @Test
    func `given the note was skipped when something is typed then it is no longer skipped`() async {
        // given — the two states are the same empty field, and the reader has just said which one
        // they are in.
        let scenario = Scenario()
        await scenario.load()
        scenario.sut.skipNote()

        // when
        scenario.sut.noteDraft = "Actually, one thing."

        // then
        #expect(scenario.sut.hasSkippedNote == false)
    }

    // MARK: - What the diff draws it against

    @Test
    func `given a comment whose lines are gone when the review is read then it is marked stale`() async {
        // given — a comment written in an earlier session against content the agent has since changed.
        let scenario = Scenario(holding: [aStoredComment(on: "file-0", at: 900, saying: "From yesterday.")])

        // when
        await scenario.load()

        // then
        #expect(scenario.sut.reviewed.map(\.isStale) == [true])
        #expect(scenario.sut.feedback(note: nil).contains("(these lines are no longer in the current diff)"))
    }
}

// MARK: -

private let aWorktree = WorktreeID(rawValue: "b7c1e0a4f2d84391")

/// The two rows `aHunk` draws: a context line carrying both numbers, and an addition carrying only
/// the new one.
private let aContextRow = DiffLinePosition(oldNumber: 1, newNumber: 1)
private let anAddition = DiffLinePosition(oldNumber: nil, newNumber: 2)

/// A comment that was written in some earlier session, so the model has one before it reads
/// anything.
private func aStoredComment(on file: String, at line: Int, saying text: String) -> ReviewComment {
    ReviewComment(
        anchor: CommentAnchor(
            file: FileID(rawValue: file),
            first: DiffLinePosition(oldNumber: nil, newNumber: line),
            last: DiffLinePosition(oldNumber: nil, newNumber: line)
        ),
        path: "Sources/\(file).swift",
        lines: CommentedLines(side: .new, first: line, last: line),
        language: "swift",
        quotedLines: ["+let answer = 42"],
        text: text
    )
}

private let aHunk = Hunk(
    index: 0,
    oldStart: 1,
    oldCount: 1,
    newStart: 1,
    newCount: 2,
    sectionHeading: nil,
    lines: [
        DiffLine(kind: .context, oldNumber: 1, newNumber: 1, text: "let answer = 42", displayColumns: 15, segments: nil),
        DiffLine(kind: .addition, oldNumber: nil, newNumber: 2, text: "let question = 6 * 9", displayColumns: 20, segments: nil)
    ]
)

/// Files named so a comment landing on the wrong row reads as a mix-up rather than as a match.
private func aChangeSet(of count: Int) -> [FileChange] {
    (0..<count).map { position in
        FileChange(
            id: FileID(rawValue: "file-\(position)"),
            path: "Sources/File\(position).swift",
            oldPath: nil,
            status: .modified,
            isBinary: false,
            isSubmodule: false,
            stats: ChangeStats(filesChanged: 1, insertions: 2, deletions: 0),
            contentHash: String(repeating: "\(position)", count: 64),
            estimatedLineCount: 2,
            isViewed: false,
            isTruncated: false,
            language: "swift"
        )
    }
}

private struct Scenario {

    let sut: ClientViewerModel
    let repository: FakeGranitaRepository
    let store: FakeReviewCommentStore
    let pasteboard: FakeReviewPasteboard

    /// Eight files, so the batch of five leaves the eighth still awaiting — which is the file a
    /// comment cannot be attached to and is therefore worth having.
    init(
        holding comments: [ReviewComment] = [],
        settings: ReviewSettings = .unset,
        loadReviewsAtStart: Bool = false
    ) {
        let files = aChangeSet(of: 8)
        let changes = WorktreeChanges(
            revision: "9d41e0c7",
            stats: ChangeStats(filesChanged: files.count, insertions: 16, deletions: 0),
            files: files,
            isTruncated: false
        )
        store = FakeReviewCommentStore(holding: comments)
        pasteboard = FakeReviewPasteboard()
        repository = FakeGranitaRepository(
            changeSet: .success(changes),
            hunks: Dictionary(uniqueKeysWithValues: files.map { ($0.id, [aHunk]) }),
            diffFailure: nil,
            viewedFailure: nil,
            linesAnswer: .failure(.fileGone),
            refusesTheFirstRead: nil,
            alsoAnswering: nil,
            holdingSettings: settings
        )
        sut = ClientViewerModel(
            worktree: aWorktree,
            macName: "MacBook Pro",
            repository: repository,
            commentStore: store,
            pasteboard: pasteboard,
            // Highlighting is beside the point here and is asserted in
            // `ClientViewerHighlightingTests`, so the lexer is built inline and never inspected.
            highlighter: FakeSyntaxHighlighter(),
            copyingLogs: FakeDiagnosticLogsCopying(answering: .success(())),
            announcing: FakeDiffReadAnnouncing(),
            onViewedCountChanged: { _, _ in },
            longWait: DiffFileWait.longWait,
            loadReviewsAtStart: loadReviewsAtStart
        )
    }

    func load() async {
        await sut.load()
        await sut.reading(0)
    }
}
