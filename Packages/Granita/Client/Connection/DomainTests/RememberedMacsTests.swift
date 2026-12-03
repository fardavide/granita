import Foundation
import Synchronization
import Testing

import CoreApiDomain
import CoreBrandingDomain
import CoreDiffDomain
import CorePairingDomain
import CoreReviewDomain

@testable import ClientConnectionDomain

/// Opening a Mac this phone has paired with before, which until 0.4.1 it could not do at all: the
/// pairing was written down and never read again, so every tap on every Mac asked for a code.
@Suite("Remembered Macs")
struct RememberedMacsTests {

    @Test
    func `given a verified local route when a prepared list is read then transport progress cannot erase that route`() async throws {
        // given
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            reportingResolutionStages: [.finding(.local), .verifying, .reading(.local)]
        )

        // when
        _ = try await scenario.sut.readWorktrees(inProject: nil, refreshing: false, reporting: { stage in
            await scenario.progress.record(stage)
        })

        // then
        #expect(await scenario.progress.stages == [.finding(.local), .verifying, .reading(.local)])
    }

    @Test
    func `given worktrees were read at home when the Mac is reopened away then its worktrees are read over Tailscale`() async throws {
        // given
        let local = ServerAddress(host: "192.168.10.24", port: 8_737)
        let tailnet = ServerAddress(host: "100.101.102.103", port: 8_737)
        let remembered = RememberedMac(
            device: aRememberedMac.device,
            fingerprint: aRememberedMac.fingerprint,
            fallbackAddress: tailnet,
            wakeAddresses: aRememberedMac.wakeAddresses
        )
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: remembered],
            resolving: .success(local),
            reportingResolutionStages: [.finding(.localAndTailnet), .verifying, .reading(.local)]
        )
        let firstRead = try await scenario.sut.readWorktrees(inProject: nil, refreshing: false, reporting: { _ in })
        try #require(scenario.opened.map(\.address) == [local])
        scenario.addresses.answerWith(.success(tailnet), reporting: [.finding(.tailnet), .verifying, .reading(.tailnet)])
        let reopened = RememberedMacRepository(reading: theMacTheReaderTapped, through: scenario.rememberedMacs)

        // when
        let read = try await reopened.readWorktrees(inProject: nil, refreshing: false, reporting: { stage in
            await scenario.progress.record(stage)
        })

        // then
        #expect(read == firstRead)
        #expect(scenario.opened.map(\.address) == [local, tailnet])
        let stages = await scenario.progress.stages
        #expect(stages.contains(.reading(.tailnet)))
        #expect(stages.contains(.reading(.local)) == false)
    }

    @Test(arguments: [true, false])
    func `given a local-only Mac when Bonjour stops answering then its previous route is used only if it verifies`(isReachable: Bool) async throws {
        // given
        let local = ServerAddress(host: "192.168.10.24", port: 8_737)
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            resolving: .success(local),
            reportingResolutionStages: [.finding(.local), .verifying, .reading(.local)],
            healthUnavailable: !isReachable
        )
        let firstRead = try await scenario.sut.readWorktrees(inProject: nil, refreshing: false, reporting: { _ in })
        let diagnostic = "Bonjour timed out looking for the Mac"
        scenario.addresses.answerWith(.failure(.unreachable(diagnostic: diagnostic)), reporting: [.finding(.local)])

        // when
        let outcome: Result<WorktreeRead, ApiFailure>
        do throws(ApiFailure) {
            outcome = .success(try await scenario.sut.readWorktrees(inProject: nil, refreshing: false, reporting: { stage in
                await scenario.progress.record(stage)
            }))
        } catch {
            outcome = .failure(error)
        }

        // then
        #expect(outcome == (isReachable ? .success(firstRead) : .failure(.unreachable(diagnostic: diagnostic))))
        let stages = await scenario.progress.stages
        #expect(stages.contains(.reading(.local)) == isReachable)
        #expect(scenario.opened.map(\.address) == [local])
    }

    @Test
    func `given a remembered Mac when live changes arrive then its snapshot reaches the reader`() async {
        // given
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])
        var updates = await scenario.sut.updates().makeAsyncIterator()

        // when
        let update = await updates.next()

        // then
        #expect(update == .snapshot(WorktreeSnapshot(worktrees: [aWorktree], scannedAt: Date(timeIntervalSince1970: 1_700_000_000))))
        #expect(await scenario.mac.asked == [.updates])
    }

    @Test(arguments: [WorktreeUpdate.unsupported, .failed(.unauthorized)])
    func `given live inventory cannot continue when observing then the event and pairing state describe the refusal`(
        update: WorktreeUpdate
    ) async {
        // given
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac], sendingUpdate: update)
        var updates = await scenario.sut.updates().makeAsyncIterator()

        // when
        let first = await updates.next()

        // then
        #expect(first == update)
        #expect(await updates.next() == nil)
        #expect(await scenario.macs.saved.isEmpty == (update == .failed(.unauthorized)))
    }

    @Test
    func `given a remembered Mac when a forced legacy refresh is requested then the refresh reaches that Mac`() async throws {
        // given
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])
        let project = ProjectID(rawValue: "refresh-project")

        // when
        _ = try await scenario.sut.refreshWorktrees(inProject: project)

        // then
        #expect(await scenario.mac.asked == [.refreshWorktrees(project)])
    }

    @Test
    func `given a remembered Mac when a prepared list is refreshed then its metadata and refresh request are forwarded`() async throws {
        // given
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])
        let project = ProjectID(rawValue: "prepared-project")

        // when
        let read = try await scenario.sut.readWorktrees(inProject: project, refreshing: true, reporting: { _ in })

        // then
        #expect(read == .prepared(WorktreeSnapshot(worktrees: [aWorktree], scannedAt: Date(timeIntervalSince1970: 1_700_000_000))))
        #expect(await scenario.mac.asked == [.readWorktrees(project, true)])
    }

    @Test
    func `given a transport reports its route when a prepared list is read then the route reaches the reader`() async throws {
        // given
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])
        await scenario.mac.reportWorktreeReadStages([.reading(.unknown), .reading(.local)])

        // when
        _ = try await scenario.sut.readWorktrees(inProject: nil, refreshing: false, reporting: { stage in
            await scenario.progress.record(stage)
        })

        // then
        #expect(await scenario.progress.stages == [.reading(.local)])
    }

    @Test
    func `given a remembered Mac when a scan is retried then the selected project and its refreshed rows are forwarded`() async throws {
        // given
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])
        let target = WorktreeScanTarget.project(ProjectID(rawValue: "draft-publisher"))

        // when
        let snapshot = try await scenario.sut.retryWorktreeScan(target)

        // then
        #expect(snapshot.worktrees == [aWorktree])
        #expect(await scenario.mac.asked == [.retryWorktreeScan(target)])
    }

    @Test
    func `given a remembered Mac when a repair is previewed then the chosen checkout and listed registrations are forwarded`() async throws {
        // given
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])
        let worktree = WorktreeID(rawValue: "stale-publisher-draft")

        // when
        let preview = try await scenario.sut.previewWorktreeRepair(worktree)

        // then
        #expect(preview.projectName == "Draft Publisher")
        #expect(preview.registrations == ["draft", "retired-preview"])
        #expect(await scenario.mac.asked == [.previewWorktreeRepair(worktree)])
    }

    @Test
    func `given a remembered Mac when a repair is approved then only that approval and the refreshed rows are forwarded`() async throws {
        // given
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])
        let approval = WorktreeRepairApproval(id: UUID())

        // when
        let snapshot = try await scenario.sut.approveWorktreeRepair(approval)

        // then
        #expect(snapshot.worktrees == [aWorktree])
        #expect(await scenario.mac.asked == [.approveWorktreeRepair(approval)])
    }

    @Test(.timeLimit(.minutes(1)))
    func `given a legacy repository when reporting a filtered worktree read then unknown reading is reported before its unchanged result arrives`() async throws {
        // given
        let project = ProjectID(rawValue: "legacy-filtered-project")
        let scenario = Scenario(suspendingWorktreeReads: true)
        let repository: any GranitaRepository = scenario.mac

        // when
        let read = Task {
            try await repository.worktrees(inProject: project, reporting: { stage in
                await scenario.progress.record(stage)
            })
        }
        await scenario.mac.waitUntilWorktreeReadStarted(inProject: project)

        // then
        #expect(await scenario.progress.stages == [.reading(.unknown)])
        #expect(await scenario.mac.asked == [.worktrees(inProject: project)])
        await scenario.mac.releaseWorktreeRead()
        #expect(try await read.value == [aWorktree])
    }

    @Test
    func `given a legacy repository refuses a filtered worktree read when reporting it then unknown reading precedes the unchanged typed refusal`() async {
        // given
        let project = ProjectID(rawValue: "legacy-refused-project")
        let failure = ApiFailure.unreachable(diagnostic: "The legacy worktree request timed out")
        let scenario = Scenario(refusing: failure)
        let repository: any GranitaRepository = scenario.mac

        // when
        await #expect(throws: failure) {
            try await repository.worktrees(inProject: project, reporting: { stage in
                await scenario.progress.record(stage)
            })
        }

        // then
        #expect(await scenario.progress.stages == [.reading(.unknown)])
        #expect(await scenario.mac.asked == [.worktrees(inProject: project)])
    }

    @Test(.timeLimit(.minutes(1)))
    func `given a remembered fallback when a worktree read is cancelled during resolution then it throws cancellation without opening a connection`() async {
        // given
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: RememberedMac(
                device: aRememberedMac.device,
                fingerprint: aRememberedMac.fingerprint,
                fallbackAddress: ServerAddress(host: "100.118.92.64", port: 8_737),
                wakeAddresses: aRememberedMac.wakeAddresses
            )],
            suspendingResolution: true
        )

        // when
        let read = Task {
            try await scenario.sut.worktrees(inProject: nil)
        }
        await scenario.addresses.waitUntilAsked()
        read.cancel()
        scenario.addresses.resumeLookup()

        // then
        await #expect(throws: ApiFailure.cancelled) {
            try await read.value
        }
        #expect(scenario.opened.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func `given a resolver returns success after cancellation when worktrees are read again then cancellation opens no connection and the next read resolves afresh`() async throws {
        // given
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            suspendingResolution: true,
            ignoringResolutionCancellation: true
        )

        // when
        let read = Task {
            try await scenario.sut.worktrees(inProject: nil)
        }
        await scenario.addresses.waitUntilAsked()
        read.cancel()
        scenario.addresses.resumeLookup()

        // then
        await #expect(throws: ApiFailure.cancelled) {
            try await read.value
        }
        #expect(scenario.opened.isEmpty)
        #expect(try await scenario.sut.worktrees(inProject: nil) == [aWorktree])
        #expect(scenario.addresses.lookups == 2)
        #expect(scenario.opened.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func `given resolution fails and a remembered fallback is used when worktrees are still pending then progress reports reading without a verified route`() async throws {
        // given
        let fallback = ServerAddress(host: "100.118.92.64", port: 8_737)
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: RememberedMac(
                device: aRememberedMac.device,
                fingerprint: aRememberedMac.fingerprint,
                fallbackAddress: fallback,
                wakeAddresses: aRememberedMac.wakeAddresses
            )],
            resolving: .failure(.unreachable(diagnostic: "The route probes could not reach the Mac")),
            reportingResolutionStages: [.finding(.local), .verifying],
            suspendingWorktreeReads: true
        )
        let repository: any GranitaRepository = scenario.sut

        // when
        let read = Task {
            try await repository.worktrees(inProject: nil, reporting: { stage in
                await scenario.progress.record(stage)
            })
        }
        await scenario.mac.waitUntilWorktreeReadStarted()

        // then
        #expect(await scenario.progress.stages == [.finding(.local), .verifying, .reading(.unknown)])
        #expect(scenario.opened.map(\.address) == [fallback])
        await scenario.mac.releaseWorktreeRead()
        #expect(try await read.value == [aWorktree])
    }

    @Test
    func `given a remembered Mac reached through a verified local route when cached worktrees are read then that route remains in progress without resolving again`() async throws {
        // given
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            resolving: .success(ServerAddress(host: "100.112.69.85", port: 8_737)),
            reportingResolutionStages: [.finding(.local), .verifying, .reading(.local)]
        )
        let repository: any GranitaRepository = scenario.sut
        _ = try await repository.worktrees(inProject: nil, reporting: { stage in
            await scenario.progress.record(stage)
        })

        // when
        let worktrees = try await repository.worktrees(inProject: nil, reporting: { stage in
            await scenario.progress.record(stage)
        })

        // then
        #expect(worktrees == [aWorktree])
        #expect(scenario.addresses.lookups == 1)
        #expect(await scenario.progress.stages == [.finding(.local), .verifying, .reading(.local), .reading(.local)])
    }

    @Test
    func `given a remembered Mac resolver reporting a local route when its worktrees are read through the repository contract then the caller receives each loading stage`() async throws {
        // given
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            resolving: .success(ServerAddress(host: "100.106.72.93", port: 8_737)),
            reportingResolutionStages: [.finding(.local), .verifying, .reading(.local)]
        )
        let repository: any GranitaRepository = scenario.sut

        // when
        let worktrees = try await repository.worktrees(inProject: nil, reporting: { stage in
            await scenario.progress.record(stage)
        })

        // then
        #expect(worktrees == [aWorktree])
        #expect(await scenario.progress.stages == [.finding(.local), .verifying, .reading(.local)])
    }

    @Test
    func `given a Mac paired with before when it is read then no code is asked for`() async throws {
        // given — the whole point. The pairing is in the Keychain under the name the browse offered,
        // and that is all it takes: nothing here spends a credential, and nothing asks for one.
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])

        // when
        let worktrees = try await scenario.sut.worktrees(inProject: nil)

        // then
        #expect(worktrees == [aWorktree])
    }

    @Test
    func `given a Mac paired with before when it is read then the session is pinned to the stored key`() async throws {
        // given — a token without the key beside it would have to be spent on whoever answered,
        // which is exactly the trust the pairing bought and would be handed back on every reconnect.
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])

        // when
        _ = try await scenario.sut.worktrees(inProject: nil)

        // then — Bonjour's fresh local answer wins over any stored fallback.
        #expect(
            scenario.opened == [
                PairedMac(
                    instance: theMacTheReaderTapped.id,
                    name: theMacTheReaderTapped.name,
                    device: aRememberedMac.device,
                    address: whereTheMacIsNow,
                    fallbackAddress: aRememberedMac.fallbackAddress,
                    fingerprint: aRememberedMac.fingerprint,
                    wakeAddresses: aRememberedMac.wakeAddresses
                )
            ]
        )
    }

    @Test
    func `given a Mac never paired with when it is read then it says the phone has to pair`() async {
        // given — reachable when the Mac revoked this phone between the list being drawn and the row
        // being tapped. Said as a refusal because that is what it is, and because the caller that
        // reads it is the one that puts the pairing screens back.
        let scenario = Scenario(remembering: [:])

        // when - then
        await #expect(throws: ApiFailure.unauthorized) {
            try await scenario.sut.worktrees(inProject: nil)
        }
    }

    @Test
    func `given a Mac already reached when it is read again then Bonjour is not asked twice`() async throws {
        // given — the sidebar and an open diff both read, and a lookup per request would put an mDNS
        // round trip in front of every one of them.
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])
        _ = try await scenario.sut.worktrees(inProject: nil)

        // when
        _ = try await scenario.sut.worktrees(inProject: nil)

        // then — one lookup, and one session: a second connection would leak a delegate and a
        // connection pool every time the phone polls.
        #expect(scenario.addresses.lookups == 1)
        #expect(scenario.opened.count == 1)
    }

    // MARK: - Every route, because every route is forwarded by hand

    @Test
    func `given a remembered Mac when each route is read then each arrives as it was asked`() async throws {
        // given — eight methods that each open a connection and pass their arguments on is eight
        // chances to pass the wrong ones, and the compiler catches almost none of it: `start` and
        // `count` are both `Int`, a file and a worktree are both opaque identifiers, and `viewed` is
        // a bare `Bool`. A swap in any of them is a phone marking the wrong file read, or reading a
        // hundred lines from line twenty when it wanted twenty from line one hundred — and one of
        // them now deletes a checkout, where the wrong identifier is the wrong worktree taken off
        // the Mac and nothing to put it back.
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])
        let patch = WorktreePatch(alias: .set("the bridge"), isPinned: true)

        // when
        _ = try await scenario.sut.projects()
        _ = try await scenario.sut.worktrees(inProject: aProject)
        _ = try await scenario.sut.update(aWorktree.id, with: patch)
        try await scenario.sut.delete(aWorktree.id)
        _ = try await scenario.sut.changes(in: aWorktree.id)
        _ = try await scenario.sut.diffs(of: [aFile], in: aWorktree.id, contextLines: 3)
        _ = try await scenario.sut.lines(of: aFile, in: aWorktree.id, side: .old, start: 100, count: 20)
        try await scenario.sut.markViewed(true, file: aFile, contentHash: "8a1c0f2", in: aWorktree.id)

        // then — in order, with every argument where it was put.
        #expect(
            await scenario.mac.asked == [
                .projects,
                .worktrees(inProject: aProject),
                .update(aWorktree.id, patch),
                .delete(aWorktree.id),
                .changes(aWorktree.id),
                .diffs([aFile], aWorktree.id, 3),
                .lines(aFile, aWorktree.id, .old, 100, 20),
                .markViewed(true, aFile, "8a1c0f2", aWorktree.id)
            ]
        )
    }

    @Test
    func `given every route read in turn when they are read then one connection serves them all`() async throws {
        // given — the sidebar reads worktrees, an open diff reads lines and marks files. A connection
        // per call would be a `URLSession`, a delegate and a connection pool per request, and an mDNS
        // lookup in front of each one.
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])

        // when
        _ = try await scenario.sut.projects()
        _ = try await scenario.sut.changes(in: aWorktree.id)
        try await scenario.sut.markViewed(true, file: aFile, contentHash: "8a1c0f2", in: aWorktree.id)

        // then
        #expect(scenario.opened.count == 1)
        #expect(scenario.addresses.lookups == 1)
    }

    @Test(arguments: Route.allCases)
    func `given a Mac that refuses when any route is read then the refusal is what comes back`(
        route: Route
    ) async {
        // given — each of the eight wraps its own call, so each has its own `catch` and its own
        // chance to swallow one. A route that returned an empty answer instead of throwing would be
        // a screen reporting no projects, or no changes, on a Mac that refused to say — which reads
        // as *nothing to review* rather than as a fault, and is the quietest way this can go wrong.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            refusing: .rateLimited
        )

        // when - then
        await #expect(throws: ApiFailure.rateLimited) {
            try await route.read(from: scenario.sut)
        }
    }

    @Test
    func `given a Mac that refuses when a write is sent then the pairing is forgotten too`() async {
        // given — a revoked token refuses everything, not only the read the list happens to make
        // first. A phone that forgot its pairing on a refused read and kept it on a refused rename
        // would recover or not depending on which screen the reader was looking at.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            refusing: .unauthorized
        )

        // when
        _ = try? await scenario.sut.update(aWorktree.id, with: WorktreePatch(alias: .cleared, isPinned: nil))

        // then
        #expect(await scenario.macs.saved.isEmpty)
    }

    @Test
    func `given a remembered Mac when the review is cleared then the request reaches that worktree`() async throws {
        // given
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])

        // when
        try await scenario.sut.putReview([], in: aWorktree.id)

        // then
        #expect(await scenario.mac.asked == [.putReview(aWorktree.id)])
    }

    @Test
    func `given a Mac that refuses when the review is sent then the pairing is forgotten too`(
    ) async {
        // given — the review's routes go through the same wrapper as everything else, which is the
        // whole point of these tests: what a refusal does to what this phone believes must not
        // depend on which route provoked it.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            refusing: .unauthorized
        )

        // when
        try? await scenario.sut.putReview([], in: aWorktree.id)

        // then
        #expect(await scenario.macs.saved.isEmpty)
    }

    @Test
    func `given a Mac answered review settings when another reader opens then it has that answer immediately`() async throws {
        // given
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])
        let settings = try await scenario.sut.reviewSettings()

        // when
        let reader = RememberedMacRepository(reading: theMacTheReaderTapped, through: scenario.rememberedMacs)

        // then
        #expect(reader.cachedReviewSettings == settings)
    }

    @Test
    func `given a repository without a shared settings cache when asked for cached settings then it returns none`() {
        let scenario = Scenario()

        #expect(scenario.mac.cachedReviewSettings == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func `given overlapping settings reads when both return then the later read supplies the opening line`(
        newerFinishesFirst: Bool
    ) async throws {
        // given
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])
        await scenario.mac.holdReviewSettingsReads()
        let older = Task { try await scenario.sut.reviewSettings() }
        await scenario.mac.waitForReviewSettingsReads(1)
        let newer = Task { try await scenario.sut.reviewSettings() }
        await scenario.mac.waitForReviewSettingsReads(2)

        // when
        let edited = ReviewSettings(openingLine: "Check the changes below.", identifier: .letters)
        if newerFinishesFirst {
            await scenario.mac.answerReviewSettingsRead(at: 1, with: edited)
            _ = try await newer.value
            await scenario.mac.answerReviewSettingsRead(at: 0, with: .unset)
            _ = try await older.value
        } else {
            await scenario.mac.answerReviewSettingsRead(at: 0, with: .unset)
            _ = try await older.value
            await scenario.mac.answerReviewSettingsRead(at: 0, with: edited)
            _ = try await newer.value
        }

        // then
        #expect(scenario.sut.cachedReviewSettings == edited)
    }

    @Test(.timeLimit(.minutes(1)))
    func `given a settings refresh is in flight when an opening line is saved then the cache keeps the saved line`() async throws {
        // given
        let scenario = Scenario(remembering: [theMacTheReaderTapped.id: aRememberedMac])
        await scenario.mac.holdReviewSettingsReads()
        let refresh = Task { try await scenario.sut.reviewSettings() }
        await scenario.mac.waitForReviewSettingsReads(1)

        // when
        let edited = ReviewSettings(openingLine: "Check the changes below.", identifier: .numbers)
        _ = try await scenario.sut.updateReviewSettings(
            ReviewSettingsPatch(openingLine: .some(edited.openingLine), identifier: edited.identifier)
        )
        await scenario.mac.answerReviewSettingsRead(at: 0, with: .unset)
        _ = try await refresh.value

        // then
        #expect(scenario.sut.cachedReviewSettings == edited)
    }

    @Test
    func `given a Mac that refuses when its review settings are read then the pairing is forgotten`(
    ) async {
        // given — a revoked token refuses the settings route as readily as the worktree list, and a
        // reader who opened Settings rather than a diff has to recover the same way.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            refusing: .unauthorized
        )

        // when
        _ = try? await scenario.sut.reviewSettings()

        // then
        #expect(await scenario.macs.saved.isEmpty)
    }

    @Test
    func `given a Mac that refuses when its review is read then the pairing is forgotten`() async {
        // given — all four of the review's calls go through the wrapper, and a rule that held for
        // three of them would recover a reader or not depending on which one they happened to make.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            refusing: .unauthorized
        )

        // when
        _ = try? await scenario.sut.review(in: aWorktree.id)

        // then
        #expect(await scenario.macs.saved.isEmpty)
    }

    @Test
    func `given a Mac that refuses when its review settings are written then the pairing is forgotten`(
    ) async {
        // given
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            refusing: .unauthorized
        )

        // when
        _ = try? await scenario.sut.updateReviewSettings(
            ReviewSettingsPatch(openingLine: .some("Mine."), identifier: nil)
        )

        // then
        #expect(await scenario.macs.saved.isEmpty)
    }

    @Test
    func `given a Mac that is unreachable when its review is read then its address is dropped`(
    ) async {
        // given — the other half of what the wrapper is for: an unreachable Mac has a stale address
        // rather than a revoked pairing, so the next read resolves again instead of re-dialling a
        // dead port.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            refusing: .unreachable(diagnostic: "NWError -65563")
        )

        // when
        _ = try? await scenario.sut.review(in: aWorktree.id)

        // then — still paired: being out of reach says nothing about whether the token is good.
        #expect(await scenario.macs.saved.isEmpty == false)
    }

    @Test
    func `given a Mac with no review route when it is asked then the pairing is kept`() async {
        // given — an absent route says the Mac is older than the feature asking, which is nothing
        // about whether this phone may still talk to it. Forgetting the pairing over one would be
        // the worst available reading, and it would unpair a reader for opening a screen.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            refusing: .routeNotServed
        )

        // when
        _ = try? await scenario.sut.reviewSettings()

        // then
        #expect(await scenario.macs.saved.isEmpty == false)
    }

    // MARK: - What a failure changes about what the phone believes

    @Test
    func `given a Mac that refuses the token when it is read then the pairing is forgotten`() async {
        // given — the Devices tab has a Revoke button, and this is what pressing it looks like from
        // here. Keeping the pairing would leave a row that opens a list which can only fail, with no
        // way back to the two credentials that would fix it.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            refusing: .unauthorized
        )

        // when
        _ = try? await scenario.sut.worktrees(inProject: nil)

        // then
        #expect(await scenario.macs.saved.isEmpty)
    }

    @Test
    func `given a Mac that could not be reached when it is read then where it was is thrown away`() async {
        // given — the one situation that makes a resolved address wrong is the Mac having restarted,
        // slept or moved network, which is what an unreachable read means. Keeping it would be an app
        // that stays broken until it is force quit.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            refusing: .unreachable(diagnostic: "The request timed out.")
        )
        _ = try? await scenario.sut.worktrees(inProject: nil)

        // when
        _ = try? await scenario.sut.worktrees(inProject: nil)

        // then — asked again, rather than answered from a reading that has already been shown wrong.
        #expect(scenario.addresses.lookups == 2)
    }

    @Test
    func `given a Mac that could not be reached when it is read then the pairing survives`() async {
        // given — a Mac that is asleep has revoked nothing. Forgetting here would send the reader
        // through the pairing screens for a machine that will answer perfectly in a minute.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            refusing: .unreachable(diagnostic: "The request timed out.")
        )

        // when
        _ = try? await scenario.sut.worktrees(inProject: nil)

        // then
        #expect(await scenario.macs.saved == [theMacTheReaderTapped.id: aRememberedMac])
    }

    @Test
    func `given a worktree that went away when it is read then nothing about the Mac changes`() async {
        // given — an agent removes one every day, and it says nothing about where the Mac is or
        // whether this phone may still talk to it. The exhaustive switch is what keeps a new refusal
        // from silently joining the two that do mean something.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            refusing: .worktreeGone
        )
        _ = try? await scenario.sut.worktrees(inProject: nil)

        // when
        _ = try? await scenario.sut.worktrees(inProject: nil)

        // then
        #expect(scenario.addresses.lookups == 1)
        #expect(await scenario.macs.saved == [theMacTheReaderTapped.id: aRememberedMac])
    }

    // MARK: - The two things that stand between a tap and a request

    @Test
    func `given a Keychain that refuses when a Mac is read then it is not reported as unpaired`() async {
        // given — `errSecInteractionNotAllowed` is transient far more often than not, so this ends in
        // the sentence with *Try Again* under it. Reported as a refusal it would send the reader to
        // spend a code they did not need to spend, leaving a second device record on the Mac.
        let scenario = Scenario(keychainRefusing: .refused(status: -25308))

        // when - then
        await #expect(
            throws: ApiFailure.unreachable(
                diagnostic: "the Keychain would not hand over this Mac's key (OSStatus -25308)"
            )
        ) {
            try await scenario.sut.worktrees(inProject: nil)
        }
    }

    @Test
    func `given something that is not a pairing stored when a Mac is read then the phone pairs again`() async {
        // given — what 0.4.0's bare tokens look like from here, and anything else a future version
        // writes. There is nothing to retry: the bytes will not become a pairing.
        let scenario = Scenario(keychainRefusing: .unreadable)

        // when - then
        await #expect(throws: ApiFailure.unauthorized) {
            try await scenario.sut.worktrees(inProject: nil)
        }
    }

    @Test
    func `given a Mac that will not resolve when it is read then the system's own words survive`() async {
        // given — the screen writes its own sentence and prints this underneath in small print, so
        // what a resolver said has to arrive intact rather than becoming advice.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            resolving: .failure(.unreachable(diagnostic: "No route to host."))
        )

        // when - then
        await #expect(throws: ApiFailure.unreachable(diagnostic: "No route to host.")) {
            try await scenario.sut.worktrees(inProject: nil)
        }
    }

    @Test
    func `given a remembered Mac with a fallback when Bonjour cannot resolve it then that address is used to connect`() async {
        // given
        let fallbackAddress = ServerAddress(host: "100.64.0.42", port: 59_144)
        let rememberedMac = RememberedMac(
            device: aRememberedMac.device,
            fingerprint: aRememberedMac.fingerprint,
            fallbackAddress: fallbackAddress,
            wakeAddresses: aRememberedMac.wakeAddresses
        )
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: rememberedMac],
            resolving: .failure(.unreachable(diagnostic: "No route to host."))
        )

        // when
        _ = try? await scenario.sut.worktrees(inProject: nil)

        // then
        #expect(scenario.opened.map(\.address) == [fallbackAddress])
    }

    @Test
    func `given local network access withheld when a Mac is read then the small print names it`() async {
        // given — the one refusal a reader can fix, and the sidebar's sentence does not offer to fix
        // it. Naming the setting in the diagnostic is the whole of what this layer can do about it;
        // the Mac list is the screen with the Settings button on it.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            resolving: .failure(.localNetworkDenied)
        )

        // when - then
        await #expect(
            throws: ApiFailure.unreachable(diagnostic: "iOS is withholding local network access from Granita")
        ) {
            try await scenario.sut.worktrees(inProject: nil)
        }
    }

    @Test
    func `given a remembered Mac with a fallback when local network access is withheld then that address is used to connect`() async {
        // given
        let fallbackAddress = ServerAddress(host: "100.64.0.43", port: 59_145)
        let rememberedMac = RememberedMac(
            device: aRememberedMac.device,
            fingerprint: aRememberedMac.fingerprint,
            fallbackAddress: fallbackAddress,
            wakeAddresses: aRememberedMac.wakeAddresses
        )
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: rememberedMac],
            resolving: .failure(.localNetworkDenied)
        )

        // when
        _ = try? await scenario.sut.worktrees(inProject: nil)

        // then
        #expect(scenario.opened.map(\.address) == [fallbackAddress])
    }
}

// MARK: - Learning a direct address from a newer Mac

extension RememberedMacsTests {

    @Test
    func `given a remembered Mac with no fallback when it is reached then its tailnet endpoint is learned and kept`() async throws {
        // given
        let tailnetEndpoint = TailnetEndpoint(host: "100.100.42.7", port: Branding.defaultPort)
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            servingHealth: HealthResponse(
                name: "Granita",
                apiVersion: Branding.apiVersion,
                serverVersion: "0.6.0",
                tailnetEndpoint: tailnetEndpoint,
                wakeAddresses: []
            )
        )

        // when
        _ = try await scenario.sut.worktrees(inProject: nil)

        // then
        #expect(
            await scenario.macs.saved[theMacTheReaderTapped.id]?.fallbackAddress
                == ServerAddress(host: tailnetEndpoint.host, port: tailnetEndpoint.port)
        )
    }

    @Test
    func `given no remembered metadata when pinned health reports a tailnet endpoint without wake addresses then only the fallback is learned`() async throws {
        // given
        let fallbackAddress = ServerAddress(host: "100.100.42.8", port: Branding.defaultPort)
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMacWithNoWakeAddress],
            servingHealth: HealthResponse(
                name: "Granita",
                apiVersion: Branding.apiVersion,
                serverVersion: "0.6.0",
                tailnetEndpoint: TailnetEndpoint(host: "100.100.42.8", port: Branding.defaultPort),
                wakeAddresses: nil
            )
        )

        // when
        _ = try await scenario.sut.worktrees(inProject: nil)

        // then
        let remembered = await scenario.macs.saved[theMacTheReaderTapped.id]
        #expect(remembered?.fallbackAddress == fallbackAddress)
        #expect(remembered?.wakeAddresses == [])
    }

    @Test
    func `given remembered metadata is missing when pinned health is unavailable then the read succeeds without rewriting it`() async throws {
        // given
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMacWithNoWakeAddress],
            healthUnavailable: true
        )

        // when
        let worktrees = try await scenario.sut.worktrees(inProject: nil)

        // then
        #expect(worktrees == [aWorktree])
        #expect(await scenario.macs.saved[theMacTheReaderTapped.id] == aRememberedMacWithNoWakeAddress)
    }
}

// MARK: - Learning how to wake a Mac paired with before this phone could

extension RememberedMacsTests {

    @Test
    func `given a remembered Mac with no hardware address when it is reached then its address is learned and kept`() async throws {
        // given — every Mac already in the Keychain when this shipped. Without the backfill the one
        // release that can wake a Mac cannot wake the Mac its reader already uses.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMacWithNoWakeAddress],
            servingWakeAddresses: ["3e:2d:c6:c3:4b:fe"]
        )

        // when
        _ = try await scenario.sut.worktrees(inProject: nil)

        // then
        #expect(
            await scenario.macs.saved[theMacTheReaderTapped.id]?.wakeAddresses.map(\.text)
                == ["3e:2d:c6:c3:4b:fe"]
        )
    }

    @Test
    func `given a remembered Mac that already knows how to be woken when it is reached then nothing is rewritten`() async throws {
        // given — the ordinary case after one backfill, and a Keychain write on every reconnection
        // would be a cost paid forever for a migration that happens once.
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMac],
            servingWakeAddresses: ["aa:bb:cc:dd:ee:ff"]
        )

        // when
        _ = try await scenario.sut.worktrees(inProject: nil)

        // then — what it was paired with, not what health just said.
        #expect(
            await scenario.macs.saved[theMacTheReaderTapped.id]?.wakeAddresses
                == aRememberedMac.wakeAddresses
        )
    }

    @Test
    func `given a Mac too old to report a hardware address when it is reached then it stays remembered and unwakeable`() async throws {
        // given
        let scenario = Scenario(
            remembering: [theMacTheReaderTapped.id: aRememberedMacWithNoWakeAddress],
            servingWakeAddresses: []
        )

        // when
        _ = try await scenario.sut.worktrees(inProject: nil)

        // then — the read still worked, which is the part that matters; the Mac is simply not
        // something this phone can wake.
        #expect(await scenario.macs.saved[theMacTheReaderTapped.id]?.wakeAddresses.isEmpty == true)
    }
}

// MARK: -

private struct Scenario {

    let sut: RememberedMacRepository
    let rememberedMacs: RememberedMacs
    let macs: FakeRememberedMacStore
    let addresses: FakeBonjourResolver
    let mac: FakeMacBehindAPairing
    let progress: FakeWorktreeReadProgressRecording

    /// Every Mac a session was opened for, which is what the pin, the token and the address are
    /// asserted through: none of the three is readable off a repository once it exists.
    var opened: [PairedMac] { connections.all }

    private let connections: OpenedConnections

    init(
        remembering: [BonjourInstanceName: RememberedMac] = [:],
        keychainRefusing refusal: RememberedMacStoreFailure? = nil,
        resolving: Result<ServerAddress, ServerAddressResolutionFailure> = .success(whereTheMacIsNow),
        reportingResolutionStages: [WorktreeReadStage] = [],
        suspendingResolution: Bool = false,
        ignoringResolutionCancellation: Bool = false,
        suspendingWorktreeReads: Bool = false,
        refusing readFailure: ApiFailure? = nil,
        sendingUpdate liveUpdate: WorktreeUpdate? = nil,
        healthUnavailable isHealthUnavailable: Bool = false,
        servingHealth healthResponse: HealthResponse? = nil,
        servingWakeAddresses wakeAddresses: [String] = []
    ) {
        macs = refusal.map(FakeRememberedMacStore.init(refusing:))
            ?? FakeRememberedMacStore(holding: remembering)
        addresses = FakeBonjourResolver(
            answering: resolving,
            suspendingLookup: suspendingResolution,
            ignoringCancellation: ignoringResolutionCancellation,
            reportingStages: reportingResolutionStages
        )
        progress = FakeWorktreeReadProgressRecording()
        let connections = OpenedConnections()
        self.connections = connections
        // One instance rather than one per connection, so a test can read what reached the Mac
        // without holding the repository the reconnection built. That the reconnection only ever
        // builds *one* is asserted separately, through `opened`.
        let mac = FakeMacBehindAPairing(
            answering: readFailure, sendingUpdate: liveUpdate, suspendingWorktreeReads: suspendingWorktreeReads
        )
        self.mac = mac
        let availableHealth: HealthResponse? = if isHealthUnavailable {
            nil
        } else {
            healthResponse ?? HealthResponse(
                name: "Granita",
                apiVersion: Branding.apiVersion,
                serverVersion: "0.6.0",
                tailnetEndpoint: nil,
                wakeAddresses: wakeAddresses
            )
        }
        rememberedMacs = RememberedMacs(
            store: macs,
            addresses: addresses,
            connect: { pairing in
                connections.opened(pairing)
                return mac
            },
            healthOf: { _, _ in availableHealth }
        )
        sut = RememberedMacRepository(reading: theMacTheReaderTapped, through: rememberedMacs)
    }
}

/// Every Mac a session was opened for, in order.
///
/// A class rather than a `Mutex` on the scenario itself: a mutex is non-copyable, so a struct
/// holding one cannot be copied — and a scenario that cannot be copied is one the closure above
/// cannot capture from.
private final class OpenedConnections: Sendable {

    var all: [PairedMac] { macs.withLock { $0 } }

    private let macs = Mutex<[PairedMac]>([])

    func opened(_ mac: PairedMac) {
        macs.withLock { $0.append(mac) }
    }
}

/// A Mac behind a pairing, which records what it was asked rather than what it answered.
///
/// **Every route is recorded because every route is hand-forwarded.** Eight methods that each open a
/// connection and pass their arguments on is eight chances to pass the wrong ones, and the type
/// checker catches almost none of it: `start` and `count` are both `Int`, a file and a worktree are
/// both opaque identifiers, and `viewed` is a bare `Bool`. What a test can see is the request that
/// arrived, so that is what this keeps.
private actor FakeMacBehindAPairing: GranitaRepository {

    private(set) var asked: [MacRequest] = []

    private let answering: ApiFailure?
    private let liveUpdate: WorktreeUpdate?
    private let suspendingWorktreeReads: Bool
    private let suspendedWorktreeRead: AsyncStream<Void>
    private let suspendedWorktreeReadContinuation: AsyncStream<Void>.Continuation
    private var worktreeReadStages: [WorktreeReadStage] = [.reading(.unknown)]
    private var holdsReviewSettingsReads = false
    private var suspendedReviewSettingsReads: [AsyncStream<ReviewSettings>.Continuation] = []

    init(answering: ApiFailure?, sendingUpdate liveUpdate: WorktreeUpdate?, suspendingWorktreeReads: Bool = false) {
        self.answering = answering
        self.liveUpdate = liveUpdate
        self.suspendingWorktreeReads = suspendingWorktreeReads
        let suspended = AsyncStream<Void>.makeStream()
        suspendedWorktreeRead = suspended.stream
        suspendedWorktreeReadContinuation = suspended.continuation
    }

    func projects() async throws(ApiFailure) -> [Project] {
        try note(.projects)
        return []
    }

    func worktrees(inProject project: ProjectID?) async throws(ApiFailure) -> [Worktree] {
        try note(.worktrees(inProject: project))
        if suspendingWorktreeReads {
            var events = suspendedWorktreeRead.makeAsyncIterator()
            _ = await events.next()
        }
        return [aWorktree]
    }

    func readWorktrees(
        inProject project: ProjectID?,
        refreshing: Bool,
        reporting progress: @escaping @Sendable (WorktreeReadStage) async -> Void
    ) async throws(ApiFailure) -> WorktreeRead {
        try note(.readWorktrees(project, refreshing))
        for stage in worktreeReadStages {
            await progress(stage)
        }
        return .prepared(WorktreeSnapshot(worktrees: [aWorktree], scannedAt: Date(timeIntervalSince1970: 1_700_000_000)))
    }

    func reportWorktreeReadStages(_ stages: [WorktreeReadStage]) {
        worktreeReadStages = stages
    }

    func refreshWorktrees(inProject project: ProjectID?) async throws(ApiFailure) -> [Worktree] {
        try note(.refreshWorktrees(project))
        return [aWorktree]
    }

    func updates() -> AsyncStream<WorktreeUpdate> {
        asked.append(.updates)
        return AsyncStream { continuation in
            if let liveUpdate {
                continuation.yield(liveUpdate)
            } else if let answering {
                continuation.yield(.failed(answering))
            } else {
                continuation.yield(.snapshot(WorktreeSnapshot(worktrees: [aWorktree], scannedAt: Date(timeIntervalSince1970: 1_700_000_000))))
            }
            continuation.finish()
        }
    }

    func retryWorktreeScan(_ target: WorktreeScanTarget) async throws(ApiFailure) -> WorktreeSnapshot {
        try note(.retryWorktreeScan(target))
        return WorktreeSnapshot(worktrees: [aWorktree], scannedAt: Date(timeIntervalSince1970: 1_800_000_111))
    }

    func previewWorktreeRepair(_ worktree: WorktreeID) async throws(ApiFailure) -> WorktreeRepairPreview {
        try note(.previewWorktreeRepair(worktree))
        return WorktreeRepairPreview(
            approval: WorktreeRepairApproval(id: UUID()),
            projectName: "Draft Publisher",
            registrations: ["draft", "retired-preview"]
        )
    }

    func approveWorktreeRepair(_ approval: WorktreeRepairApproval) async throws(ApiFailure) -> WorktreeSnapshot {
        try note(.approveWorktreeRepair(approval))
        return WorktreeSnapshot(worktrees: [aWorktree], scannedAt: Date(timeIntervalSince1970: 1_800_000_222))
    }

    func waitUntilWorktreeReadStarted(inProject project: ProjectID? = nil) async {
        while asked.contains(.worktrees(inProject: project)) == false {
            await Task.yield()
        }
    }

    func releaseWorktreeRead() {
        suspendedWorktreeReadContinuation.finish()
    }

    func update(_ worktree: WorktreeID, with patch: WorktreePatch) async throws(ApiFailure) -> Worktree {
        try note(.update(worktree, patch))
        return aWorktree
    }

    func delete(_ worktree: WorktreeID) async throws(ApiFailure) {
        try note(.delete(worktree))
    }

    func changes(in worktree: WorktreeID) async throws(ApiFailure) -> WorktreeChanges {
        try note(.changes(worktree))
        return WorktreeChanges(revision: aWorktree.revision, stats: .zero, files: [], isTruncated: false)
    }

    func diffs(
        of files: [FileID],
        in worktree: WorktreeID,
        contextLines: Int
    ) async throws(ApiFailure) -> [FileDiff] {
        try note(.diffs(files, worktree, contextLines))
        return []
    }

    func lines(
        of file: FileID,
        in worktree: WorktreeID,
        side: DiffSide,
        start: Int,
        count: Int
    ) async throws(ApiFailure) -> FileLines {
        try note(.lines(file, worktree, side, start, count))
        return FileLines(lines: [], eof: false)
    }

    func image(of file: FileID, in worktree: WorktreeID, side: DiffSide) async throws(ApiFailure) -> Data {
        try note(.image(file, worktree, side))
        return Data()
    }

    func markViewed(
        _ viewed: Bool,
        file: FileID,
        contentHash: String,
        in worktree: WorktreeID
    ) async throws(ApiFailure) {
        try note(.markViewed(viewed, file, contentHash, worktree))
    }

    // The review's four calls go through the same wrapper as everything else, which is the whole
    // point of these tests: what a failure does to what this phone remembers must not depend on
    // which route provoked it.
    func review(in worktree: WorktreeID) async throws(ApiFailure) -> [ReviewComment] {
        try note(.review(worktree))
        return []
    }

    func putReview(_ comments: [ReviewComment], in worktree: WorktreeID) async throws(ApiFailure) {
        try note(.putReview(worktree))
    }

    func reviewSettings() async throws(ApiFailure) -> ReviewSettings {
        try note(.reviewSettings)
        guard holdsReviewSettingsReads else { return .unset }
        let (stream, continuation) = AsyncStream<ReviewSettings>.makeStream()
        suspendedReviewSettingsReads.append(continuation)
        var answers = stream.makeAsyncIterator()
        guard let answer = await answers.next() else { throw .cancelled }
        return answer
    }

    func holdReviewSettingsReads() {
        holdsReviewSettingsReads = true
    }

    func waitForReviewSettingsReads(_ count: Int) async {
        while suspendedReviewSettingsReads.count < count && !Task.isCancelled {
            await Task.yield()
        }
    }

    func answerReviewSettingsRead(at index: Int, with settings: ReviewSettings) {
        let continuation = suspendedReviewSettingsReads.remove(at: index)
        continuation.yield(settings)
        continuation.finish()
    }

    func updateReviewSettings(
        _ patch: ReviewSettingsPatch
    ) async throws(ApiFailure) -> ReviewSettings {
        try note(.updateReviewSettings)
        return ReviewSettings(openingLine: patch.openingLine ?? nil, identifier: patch.identifier ?? .letters)
    }

    private func note(_ request: MacRequest) throws(ApiFailure) {
        asked.append(request)
        if let answering { throw answering }
    }
}

/// Every route, as something a test can call without caring what it answers.
///
/// It exists so the eight are covered by one `@Test(arguments:)` rather than by eight near-identical
/// bodies — and so that adding a ninth to `GranitaRepository` is a line here rather than the one
/// unwrapped route nobody noticed.
enum Route: CaseIterable, Sendable {

    case projects
    case worktrees
    case refreshWorktrees
    case worktreesReportingProgress
    case retryWorktreeScan
    case previewWorktreeRepair
    case approveWorktreeRepair
    case update
    case delete
    case changes
    case lines
    case diffs
    case image
    case markViewed

    func read(from repository: RememberedMacRepository) async throws(ApiFailure) {
        switch self {
        case .projects:
            _ = try await repository.projects()
        case .worktrees:
            _ = try await repository.worktrees(inProject: nil)
        case .refreshWorktrees:
            _ = try await repository.refreshWorktrees(inProject: aProject)
        case .worktreesReportingProgress:
            _ = try await repository.worktrees(inProject: aProject, reporting: { _ in })
        case .retryWorktreeScan:
            _ = try await repository.retryWorktreeScan(.project(aProject))
        case .previewWorktreeRepair:
            _ = try await repository.previewWorktreeRepair(aWorktree.id)
        case .approveWorktreeRepair:
            _ = try await repository.approveWorktreeRepair(WorktreeRepairApproval(id: UUID()))
        case .update:
            _ = try await repository.update(aWorktree.id, with: WorktreePatch(alias: .cleared, isPinned: nil))
        case .delete:
            try await repository.delete(aWorktree.id)
        case .changes:
            _ = try await repository.changes(in: aWorktree.id)
        case .lines:
            _ = try await repository.lines(of: aFile, in: aWorktree.id, side: .old, start: 1, count: 20)
        case .diffs:
            _ = try await repository.diffs(of: [aFile], in: aWorktree.id, contextLines: 3)
        case .image:
            _ = try await repository.image(of: aFile, in: aWorktree.id, side: .old)
        case .markViewed:
            try await repository.markViewed(true, file: aFile, contentHash: "8a1c0f2", in: aWorktree.id)
        }
    }
}

/// One request as it reached the Mac, arguments and all.
private enum MacRequest: Hashable, Sendable {
    case projects
    case worktrees(inProject: ProjectID?)
    case readWorktrees(ProjectID?, Bool)
    case refreshWorktrees(ProjectID?)
    case updates
    case retryWorktreeScan(WorktreeScanTarget)
    case previewWorktreeRepair(WorktreeID)
    case approveWorktreeRepair(WorktreeRepairApproval)
    case update(WorktreeID, WorktreePatch)
    case delete(WorktreeID)
    case changes(WorktreeID)
    case diffs([FileID], WorktreeID, Int)
    case lines(FileID, WorktreeID, DiffSide, Int, Int)
    case image(FileID, WorktreeID, DiffSide)
    case markViewed(Bool, FileID, String, WorktreeID)
    case review(WorktreeID)
    case putReview(WorktreeID)
    case reviewSettings
    case updateReviewSettings
}

private let theMacTheReaderTapped = DiscoveredServer(
    id: BonjourInstanceName(rawValue: "Davide's MacBook Pro"),
    name: "Davide's MacBook Pro"
)

private let aRememberedMac = RememberedMac(
    device: PairedDevice(
        token: PairingToken(rawValue: "1f0e4d7c6b5a49382736251403f2e1d0"),
        deviceId: DeviceId(rawValue: "8C4F2A11-0000-4E5D-9A3B-77F1C0DE0001"),
        serverInstanceId: ServerInstanceId(rawValue: "3B9AC0DE-1111-4A2C-8D6E-55E0B1CAFE22")
    ),
    fingerprint: SpkiFingerprint(rawValue: "cf83e1357eefb8bdf1542850d66d8007"),
    fallbackAddress: nil,
    wakeAddresses: HardwareAddress.all(in: ["3e:2d:c6:c3:4b:fe"])
)

/// A pairing written before health carried a hardware address, which is what every Mac already in a
/// reader's Keychain looks like on the day this ships.
private let aRememberedMacWithNoWakeAddress = RememberedMac(
    device: aRememberedMac.device,
    fingerprint: aRememberedMac.fingerprint,
    fallbackAddress: nil,
    wakeAddresses: []
)

/// The fresh local answer, preferred over any stable remote fallback.
private let whereTheMacIsNow = ServerAddress(host: "davides-macbook-pro.local", port: 61_022)

private let aProject = ProjectID(rawValue: "a1b2c3")

private let aFile = FileID(rawValue: "d4e5f6")

private let aWorktree = Worktree(
    id: WorktreeID(rawValue: "3f9c1a"),
    projectId: ProjectID(rawValue: "a1b2c3"),
    projectName: "Granita",
    branch: "main",
    isPrimary: true,
    isDetached: false,
    isLocked: false,
    hasUnbornHead: false,
    alias: nil,
    suggestedAlias: nil,
    displayName: "main",
    directoryName: "Granita",
    isPinned: false,
    stats: .zero,
    lastModified: Date(timeIntervalSince1970: 1_756_000_000),
    revision: "8a1c0f2"
)
