import Foundation
import Synchronization

import CoreApiDomain
import CoreDiffDomain
import CorePairingDomain
import CoreReviewDomain

/// Every Mac this phone has paired with before, and the one live connection to each.
///
/// **It exists because reaching a remembered Mac is three things, none of which a screen may do.**
/// The pairing is in the Keychain, Bonjour is the freshest local answer for where the Mac is, and a
/// stable tailnet endpoint is the fallback when Bonjour cannot cross the network boundary. The
/// session that carries a request is pinned to the key pairing bought whichever route wins.
///
/// Keep a session per Mac for diff requests and live updates. Worktree list reads verify
/// reachability again because the phone can change networks while no request is running.
///
/// The sidebar and an open diff read concurrently, so the actor owns their shared session cache.
public actor RememberedMacs {

    private let store: any RememberedMacStore
    private let addresses: any ServerAddressResolving

    /// How a pairing becomes something that can be read from. A closure because building one means
    /// naming a session pinned to that Mac's key, which is `Data`'s to know and not this layer's.
    private let connect: @Sendable (PairedMac) -> any GranitaRepository

    /// What that Mac says about itself, asked through the key this phone already trusts.
    ///
    /// A bounded probe for metadata backfill and for a previously verified LAN address when
    /// discovery fails. Reading health needs the HTTP client built by `Data`.
    private let healthOf: @Sendable (ServerAddress, SpkiFingerprint) async -> HealthResponse?

    private var reached: [BonjourInstanceName: ReachedMac] = [:]

    /// Settings outlive a worktree and a connection route. Copy reads them synchronously.
    private nonisolated let reviewSettingsCache = Mutex<[BonjourInstanceName: CachedReviewSettings]>([:])

    /// Macs already backfilled this run, so a Mac with genuinely no addresses is asked once rather
    /// than on every reconnection.
    private var refreshed: Set<BonjourInstanceName> = []

    public init(
        store: any RememberedMacStore,
        addresses: any ServerAddressResolving,
        connect: @escaping @Sendable (PairedMac) -> any GranitaRepository,
        healthOf: @escaping @Sendable (ServerAddress, SpkiFingerprint) async -> HealthResponse?
    ) {
        self.store = store
        self.addresses = addresses
        self.connect = connect
        self.healthOf = healthOf
    }

    /// Something that can read that Mac, opening a connection to it if there is not one already.
    ///
    /// **A Mac this phone has no pairing for is `unauthorized` rather than an error of its own**, and
    /// that is what makes the state recoverable: the caller forgets it on exactly that answer, and
    /// the next tap on its row goes to the pairing screens instead of here.
    func connection(to server: DiscoveredServer) async throws(ApiFailure) -> any GranitaRepository {
        try await connection(to: server, reporting: { _ in })
    }

    func connection(
        to server: DiscoveredServer,
        reporting progress: @escaping @Sendable (WorktreeReadStage) async -> Void
    ) async throws(ApiFailure) -> any GranitaRepository {
        if let reached = reached[server.id] {
            await progress(.reading(reached.route))
            return reached.repository
        }
        return try await reconnect(to: server, reporting: progress)
    }

    func reconnect(
        to server: DiscoveredServer,
        reporting progress: @escaping @Sendable (WorktreeReadStage) async -> Void
    ) async throws(ApiFailure) -> any GranitaRepository {
        let remembered: RememberedMac?
        do {
            remembered = try await store.remembered(server.id)
        } catch {
            // Switched rather than caught clause by clause: a `catch` per case is not exhaustive to
            // the compiler however many of them there are, so the do block would still rethrow the
            // Keychain's own vocabulary into a signature that speaks the Mac's.
            switch error {
            case .unreadable:
                // Something is filed under this Mac and it is not a pairing, so this phone cannot
                // reach it and cannot be told anything by retrying. Said as "pair again", which is
                // both true and the one thing that clears it.
                throw ApiFailure.unauthorized
            case .refused(let status):
                // Transient far more often than not — `errSecInteractionNotAllowed` is the common
                // one — so it ends in the sentence with *Try Again* under it, not in a re-pairing.
                throw ApiFailure.unreachable(
                    diagnostic: "the Keychain would not hand over this Mac's key (OSStatus \(status))"
                )
            }
        }
        guard let remembered else {
            throw ApiFailure.unauthorized
        }

        let address: ServerAddress
        let observation = WorktreeReadProgressRelay(reporting: progress)
        do {
            address = try await addresses.address(of: server, reporting: { stage in
                await observation.report(stage)
            })
        } catch {
            guard Task.isCancelled == false else { throw .cancelled }
            switch error {
            case .unreachable(let diagnostic):
                if let cached = reached[server.id], cached.route == .local {
                    await observation.report(.verifying)
                    let health = await healthOf(cached.mac.address, remembered.fingerprint)
                    guard Task.isCancelled == false else { throw .cancelled }
                    if health != nil {
                        address = cached.mac.address
                        await observation.report(.reading(.local))
                        break
                    }
                }
                guard let fallbackAddress = remembered.fallbackAddress else {
                    throw ApiFailure.unreachable(diagnostic: diagnostic)
                }
                address = fallbackAddress
                await observation.report(.reading(.unknown))
            case .localNetworkDenied:
                guard let fallbackAddress = remembered.fallbackAddress else {
                    // The one refusal a reader can fix, and the sentence the sidebar draws does not
                    // offer to fix it — this is the small print under it, which is where a fact nobody
                    // can act on from here belongs. The Mac list is the screen with the Settings button.
                    throw ApiFailure.unreachable(
                        diagnostic: "iOS is withholding local network access from Granita"
                    )
                }
                address = fallbackAddress
                await observation.report(.reading(.unknown))
            }
        }

        let paired = PairedMac(
            instance: server.id,
            name: server.name,
            device: remembered.device,
            address: address,
            fallbackAddress: remembered.fallbackAddress,
            fingerprint: remembered.fingerprint,
            wakeAddresses: remembered.wakeAddresses
        )
        let route = await observation.route
        guard Task.isCancelled == false else { throw .cancelled }
        if let reached = reached[server.id], reached.mac == paired, reached.route == route {
            return reached.repository
        }
        let connection = connect(paired)
        reached[server.id] = ReachedMac(mac: paired, repository: connection, route: route)
        await refreshMetadata(of: paired)
        return connection
    }

    /// Learns reachability metadata a newer Mac can add to an existing pairing.
    ///
    /// Existing pairings have neither the wake addresses added in 0.6.0 nor the tailnet endpoint
    /// added later. Reading health after a successful resolution upgrades either one without asking
    /// the reader to revoke a device and pair again.
    ///
    /// **Silent throughout, and deliberately.** An older Mac, a failed metadata read or a refused
    /// Keychain update leaves the pairing exactly as capable as it was before this refresh.
    private func refreshMetadata(of paired: PairedMac) async {
        guard (paired.wakeAddresses.isEmpty || paired.fallbackAddress == nil),
              refreshed.contains(paired.instance) == false
        else {
            return
        }
        refreshed.insert(paired.instance)
        guard let health = await healthOf(paired.address, paired.fingerprint) else { return }
        let wakeAddresses = paired.wakeAddresses.isEmpty
            ? HardwareAddress.all(in: health.wakeAddresses ?? [])
            : paired.wakeAddresses
        let fallbackAddress = paired.fallbackAddress ?? health.tailnetEndpoint.map {
            ServerAddress(host: $0.host, port: $0.port)
        }
        guard wakeAddresses != paired.wakeAddresses || fallbackAddress != paired.fallbackAddress else { return }
        try? await store.remember(
            PairedMac(
                instance: paired.instance,
                name: paired.name,
                device: paired.device,
                address: paired.address,
                fallbackAddress: fallbackAddress,
                fingerprint: paired.fingerprint,
                wakeAddresses: wakeAddresses
            )
        )
    }

    /// Drops a route after a request loses contact, so the next request resolves again.
    func lostContact(with mac: BonjourInstanceName) {
        reached[mac] = nil
    }

    nonisolated func cachedReviewSettings(for mac: BonjourInstanceName) -> ReviewSettings? {
        reviewSettingsCache.withLock { $0[mac]?.settings }
    }

    func reviewSettings(for server: DiscoveredServer) async throws(ApiFailure) -> ReviewSettings {
        let startedAt = ContinuousClock.now
        let settings = try await connection(to: server).reviewSettings()
        return reviewSettingsCache.withLock { cache in
            if let current = cache[server.id], current.effectiveAt > startedAt {
                return current.settings
            }
            cache[server.id] = CachedReviewSettings(settings: settings, effectiveAt: startedAt)
            return settings
        }
    }

    func updateReviewSettings(
        _ patch: ReviewSettingsPatch,
        for server: DiscoveredServer
    ) async throws(ApiFailure) -> ReviewSettings {
        let settings = try await connection(to: server).updateReviewSettings(patch)
        // A read already in flight can carry the value from before this successful write.
        reviewSettingsCache.withLock {
            $0[server.id] = CachedReviewSettings(settings: settings, effectiveAt: .now)
        }
        return settings
    }

    /// Forgets a Mac entirely, because it no longer honours what this phone holds.
    ///
    /// **Silent on failure, and the failure is survivable.** A Keychain that will not delete leaves a
    /// pairing the Mac has already revoked, which is a row that opens a worktree list that cannot
    /// load — the state the reader is in anyway, and one more tap away from the same place.
    func forget(_ mac: BonjourInstanceName) async {
        reached[mac] = nil
        reviewSettingsCache.withLock { $0[mac] = nil }
        try? await store.forget(mac)
    }

    private struct ReachedMac: Sendable {
        let mac: PairedMac
        let repository: any GranitaRepository
        let route: WorktreeConnectionRoute
    }

    private struct CachedReviewSettings: Sendable {
        let settings: ReviewSettings
        let effectiveAt: ContinuousClock.Instant
    }
}

private actor WorktreeReadProgressRelay {

    private(set) var route: WorktreeConnectionRoute = .unknown

    private let reporting: @Sendable (WorktreeReadStage) async -> Void

    init(reporting: @escaping @Sendable (WorktreeReadStage) async -> Void) {
        self.reporting = reporting
    }

    func report(_ stage: WorktreeReadStage) async {
        if case .reading(let route) = stage { self.route = route }
        await reporting(stage)
    }
}

// MARK: -

/// The read API of a Mac this phone paired with at some point in the past.
///
/// Every call goes through the connection above, which is opened on the first one — so the wait for
/// a Keychain read and an mDNS lookup lands inside the worktree list's own loading state rather than
/// on a screen invented to hold it. **That is the whole reason this type exists**: the alternative
/// is a screen between the Mac list and the worktrees, and design §5 is explicit that a Mac already
/// paired with belongs straight in its worktrees.
///
/// **Two failures change what this phone believes, and they are the reason each call is wrapped.** A
/// refusal means the Mac revoked this pairing, so it is forgotten and the row goes back to offering
/// the pairing screens; being unreachable means the address is stale, so it is dropped and the next
/// read resolves again. Everything else is passed up untouched.
public struct RememberedMacRepository: GranitaRepository {

    private let server: DiscoveredServer
    private let macs: RememberedMacs
    private let liveUpdates: WorktreeUpdates

    public init(reading server: DiscoveredServer, through macs: RememberedMacs) {
        self.server = server
        self.macs = macs
        liveUpdates = WorktreeUpdates { receive throws(ApiFailure) in
            do throws(ApiFailure) {
                let repository = try await macs.connection(to: server)
                guard !Task.isCancelled else { throw .cancelled }
                for await update in await repository.updates() {
                    guard !Task.isCancelled else { throw .cancelled }
                    switch update {
                    case .snapshot(let snapshot): await receive(snapshot)
                    case .failed(let failure): throw failure
                    case .unsupported: throw .routeNotServed
                    }
                }
            } catch {
                throw await Self.noted(error, server: server, macs: macs)
            }
        }
    }

    public func updates() async -> AsyncStream<WorktreeUpdate> {
        await liveUpdates.stream()
    }

    public func retryWorktreeScan(_ target: WorktreeScanTarget) async throws(ApiFailure) -> WorktreeSnapshot {
        do {
            return try await macs.connection(to: server).retryWorktreeScan(target)
        } catch {
            throw await noted(error)
        }
    }

    public func previewWorktreeRepair(_ worktree: WorktreeID) async throws(ApiFailure) -> WorktreeRepairPreview {
        do {
            return try await macs.connection(to: server).previewWorktreeRepair(worktree)
        } catch {
            throw await noted(error)
        }
    }

    public func approveWorktreeRepair(_ approval: WorktreeRepairApproval) async throws(ApiFailure) -> WorktreeSnapshot {
        do {
            return try await macs.connection(to: server).approveWorktreeRepair(approval)
        } catch {
            throw await noted(error)
        }
    }

    public func projects() async throws(ApiFailure) -> [Project] {
        do {
            return try await macs.connection(to: server).projects()
        } catch {
            throw await noted(error)
        }
    }

    public func worktrees(inProject project: ProjectID?) async throws(ApiFailure) -> [Worktree] {
        do {
            return try await macs.connection(to: server).worktrees(inProject: project)
        } catch {
            throw await noted(error)
        }
    }

    public func refreshWorktrees(inProject project: ProjectID?) async throws(ApiFailure) -> [Worktree] {
        do {
            return try await macs.connection(to: server).refreshWorktrees(inProject: project)
        } catch {
            throw await noted(error)
        }
    }

    public func worktrees(
        inProject project: ProjectID?,
        reporting progress: @escaping @Sendable (WorktreeReadStage) async -> Void
    ) async throws(ApiFailure) -> [Worktree] {
        do {
            return try await macs.connection(to: server, reporting: progress).worktrees(inProject: project)
        } catch {
            throw await noted(error)
        }
    }

    public func readWorktrees(
        inProject project: ProjectID?,
        refreshing: Bool,
        reporting progress: @escaping @Sendable (WorktreeReadStage) async -> Void
    ) async throws(ApiFailure) -> WorktreeRead {
        do {
            return try await macs.reconnect(to: server, reporting: progress)
                .readWorktrees(inProject: project, refreshing: refreshing, reporting: { stage in
                    guard stage != .reading(.unknown) else { return }
                    await progress(stage)
                })
        } catch {
            throw await noted(error)
        }
    }

    public func update(
        _ worktree: WorktreeID,
        with patch: WorktreePatch
    ) async throws(ApiFailure) -> Worktree {
        do {
            return try await macs.connection(to: server).update(worktree, with: patch)
        } catch {
            throw await noted(error)
        }
    }

    public func delete(_ worktree: WorktreeID) async throws(ApiFailure) {
        do {
            try await macs.connection(to: server).delete(worktree)
        } catch {
            throw await noted(error)
        }
    }

    public func changes(in worktree: WorktreeID) async throws(ApiFailure) -> WorktreeChanges {
        do {
            return try await macs.connection(to: server).changes(in: worktree)
        } catch {
            throw await noted(error)
        }
    }

    public func diffs(
        of files: [FileID],
        in worktree: WorktreeID,
        contextLines: Int
    ) async throws(ApiFailure) -> [FileDiff] {
        do {
            return try await macs.connection(to: server)
                .diffs(of: files, in: worktree, contextLines: contextLines)
        } catch {
            throw await noted(error)
        }
    }

    public func lines(
        of file: FileID,
        in worktree: WorktreeID,
        side: DiffSide,
        start: Int,
        count: Int
    ) async throws(ApiFailure) -> FileLines {
        do {
            return try await macs.connection(to: server)
                .lines(of: file, in: worktree, side: side, start: start, count: count)
        } catch {
            throw await noted(error)
        }
    }

    public func image(
        of file: FileID,
        in worktree: WorktreeID,
        side: DiffSide
    ) async throws(ApiFailure) -> Data {
        do {
            return try await macs.connection(to: server).image(of: file, in: worktree, side: side)
        } catch {
            throw await noted(error)
        }
    }

    public func markViewed(
        _ viewed: Bool,
        file: FileID,
        contentHash: String,
        in worktree: WorktreeID
    ) async throws(ApiFailure) {
        do {
            try await macs.connection(to: server)
                .markViewed(viewed, file: file, contentHash: contentHash, in: worktree)
        } catch {
            throw await noted(error)
        }
    }

    public func review(in worktree: WorktreeID) async throws(ApiFailure) -> [ReviewComment] {
        do {
            return try await macs.connection(to: server).review(in: worktree)
        } catch {
            throw await noted(error)
        }
    }

    public func putReview(
        _ comments: [ReviewComment],
        in worktree: WorktreeID
    ) async throws(ApiFailure) {
        do {
            try await macs.connection(to: server).putReview(comments, in: worktree)
        } catch {
            throw await noted(error)
        }
    }

    public func reviewSettings() async throws(ApiFailure) -> ReviewSettings {
        do {
            return try await macs.reviewSettings(for: server)
        } catch {
            throw await noted(error)
        }
    }

    public var cachedReviewSettings: ReviewSettings? { macs.cachedReviewSettings(for: server.id) }

    public func updateReviewSettings(
        _ patch: ReviewSettingsPatch
    ) async throws(ApiFailure) -> ReviewSettings {
        do {
            return try await macs.updateReviewSettings(patch, for: server)
        } catch {
            throw await noted(error)
        }
    }

    /// What a failure means to what this phone remembers, handing the failure straight back.
    ///
    /// **It returns rather than throwing, and the `throw` stays at each of the seven call sites.** A
    /// `-> Never` version reads more tidily and is a worse thing to own: the compiler treats the line
    /// after an unreachable call as dead, so llvm-cov reports every one of those `catch` arms as a
    /// region with no coverage even while a test is running through it — seven arms this project's
    /// ratchet would charge for and no test could ever pay off. Returning the value keeps the
    /// measurement honest, and a rethrow spelled out seven times is visible when one is missing.
    private func noted(_ failure: ApiFailure) async -> ApiFailure {
        await Self.noted(failure, server: server, macs: macs)
    }

    private static func noted(_ failure: ApiFailure, server: DiscoveredServer, macs: RememberedMacs) async -> ApiFailure {
        switch failure {
        case .unauthorized:
            // The Mac withdrew this pairing — the Devices tab has a Revoke button and this is what
            // pressing it looks like from here. Nothing this phone holds is worth anything any more,
            // so it stops pretending it is paired and the row goes back to offering the two
            // credentials.
            await macs.forget(server.id)
        case .unreachable:
            await macs.lostContact(with: server.id)
        // Answers rather than faults, and a cancellation is not even that: none of them says
        // anything about where the Mac is or whether this phone may still talk to it.
        // An absent route joins them: it says the Mac is older than the feature asking, which is
        // nothing about where that Mac is or whether this phone may still talk to it. Forgetting the
        // pairing over one would be the worst possible reading of it.
        case .pairingExpired, .rateLimited, .projectNotVisible, .worktreeGone, .worktreeNotDeletable,
             .fileGone, .staleContentHash, .gitFailure, .tooLarge, .badRequest,
             .unsupportedApiVersion, .requestNotBuildable, .cancelled, .notUnderstood,
             .routeNotServed:
            break
        }
        return failure
    }
}
