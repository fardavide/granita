import SwiftUI

import ClientMacDomain
import ClientViewerPresentation
import ClientWorktreesDomain
import ClientWorktreesPresentation
import CoreApiDomain
import CoreDiffDomain

@MainActor
struct LiveWorktreeFixture: View {
    @State private var repository: FakeGranitaRepository
    @State private var model: ClientViewerModel
    private let reviewed: WorktreeID
    private let other: WorktreeID

    init() {
        let reviewed = WorktreeID(rawValue: "reviewed-worktree")
        let other = WorktreeID(rawValue: "other-worktree")
        let repository = FakeGranitaRepository(liveWorktrees: [reviewed, other])
        self.reviewed = reviewed
        self.other = other
        _repository = State(initialValue: repository)
        _model = State(initialValue: ClientViewerModel(
            worktree: reviewed, macName: "Fixture Mac", repository: repository,
            commentStore: FakeReviewCommentStore(), pasteboard: FakeReviewPasteboard(),
            highlighter: FakeSyntaxHighlighter(), copyingLogs: FakeDiagnosticLogsCopying(answering: .success(())),
            announcing: FakeDiffReadAnnouncing(), onViewedCountChanged: { _, _ in }, longWait: .seconds(60)
        ))
    }

    var body: some View {
        NavigationStack {
            WorktreeDiffScreen(worktreeName: "Live review", model: model, onPairAgain: {})
                .toolbar {
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button("Change A") { repository.change(reviewed) }
                            .accessibilityLabel("Change this worktree")
                        Button("Change B") { repository.change(other) }
                            .accessibilityLabel("Change other worktree")
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack {
                        Text("Review reads")
                            .accessibilityIdentifier("live-probe.reads")
                            .accessibilityValue(String(repository.readCount(in: reviewed)))
                        Text("Other revision")
                            .accessibilityIdentifier("live-probe.otherRevision")
                            .accessibilityValue(String(repository.revision(in: other)))
                        ContextAnimationProbe().frame(height: 20)
                    }
                    .font(.caption)
                }
        }
        .preferredColorScheme(.light)
        .transaction { transaction in
            if ProcessInfo.processInfo.arguments.contains("disable-test-animations") {
                transaction.disablesAnimations = true
                transaction.animation = nil
            }
        }
    }
}

@MainActor
struct LiveWorktreeSidebarFixture: View {
    @State private var repository: FakeGranitaRepository
    @State private var sidebar: ClientWorktreesModel
    @State private var selection: ReaderWorktreeSelection
    private let reviewed: WorktreeID
    private let other: WorktreeID

    init() {
        let reviewed = WorktreeID(rawValue: "reviewed-worktree")
        let other = WorktreeID(rawValue: "other-worktree")
        let repository = FakeGranitaRepository(liveWorktrees: [reviewed, other])
        self.reviewed = reviewed
        self.other = other
        _selection = State(initialValue: .chosen(reviewed, name: "Review A"))
        _repository = State(initialValue: repository)
        _sidebar = State(initialValue: ClientWorktreesModel(
            macName: "Fixture Mac", repository: repository,
            preferences: LiveWorktreePreferences(),
            copyingLogs: FakeDiagnosticLogsCopying(answering: .success(())),
            announcing: LiveWorktreeAnnouncements(),
            now: { Date(timeIntervalSince1970: 1_000) }
        ))
    }

    var body: some View {
        worktrees
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button("Change this worktree") { repository.change(reviewed) }
                Button("Change other worktree") { repository.change(other) }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { controls }
        .preferredColorScheme(.light)
        .transaction { transaction in
            if ProcessInfo.processInfo.arguments.contains("disable-test-animations") {
                transaction.disablesAnimations = true
                transaction.animation = nil
            }
        }
    }

    private var worktrees: some View {
            MacWorktreeScreen(
                model: sidebar, selection: $selection, onPairAgain: {},
                onOpenSettings: nil, onOpenProjects: nil,
                source: { Text("Fixture Mac") }, settings: { Text("Fixture settings") }
            ) { id, name, _, sidebar in
                WorktreeDiffScreen(
                    worktreeName: name,
                    model: ClientViewerModel(
                        worktree: id, macName: "Fixture Mac", repository: repository,
                        commentStore: FakeReviewCommentStore(), pasteboard: FakeReviewPasteboard(),
                        highlighter: FakeSyntaxHighlighter(), copyingLogs: FakeDiagnosticLogsCopying(answering: .success(())),
                        announcing: FakeDiffReadAnnouncing(),
                        onViewedCountChanged: { id, count in sidebar.recordViewedCount(count, on: id) },
                        longWait: .seconds(60)
                    ),
                    onPairAgain: {}
                )
            }
    }

    private var controls: some View {
                VStack {
                    Text("Review reads")
                        .accessibilityIdentifier("live-probe.reads")
                        .accessibilityValue(String(repository.readCount(in: reviewed)))
                    Text("Live subscriptions")
                        .accessibilityIdentifier("live-probe.subscriptions")
                        .accessibilityValue(String(repository.subscriptionCount))
                    Text("Other revision")
                        .accessibilityIdentifier("live-probe.otherRevision")
                        .accessibilityValue(String(repository.revision(in: other)))
                    ContextAnimationProbe().frame(height: 20)
                }
                .font(.caption)
    }
}

@MainActor
struct LiveWorktreeListFixture: View {
    private enum Destination: Hashable {
        case fixtureMac
    }

    @State private var path: NavigationPath
    @State private var repository: FakeGranitaRepository
    @State private var sidebar: ClientWorktreesModel
    private let opensFromMacList: Bool
    private let other: WorktreeID

    init(opensFromMacList: Bool = false) {
        let reviewed = WorktreeID(rawValue: "reviewed-worktree")
        let other = WorktreeID(rawValue: "other-worktree")
        let repository = FakeGranitaRepository(liveWorktrees: [reviewed, other])
        var path = NavigationPath()
        if opensFromMacList {
            // Match the mobile app's pushed split screen and give its two worktrees distinct diffs.
            path.append(Destination.fixtureMac)
            repository.change(reviewed)
        }
        self.opensFromMacList = opensFromMacList
        self.other = other
        _path = State(initialValue: path)
        _repository = State(initialValue: repository)
        _sidebar = State(initialValue: ClientWorktreesModel(
            macName: "Fixture Mac", repository: repository,
            preferences: LiveWorktreePreferences(),
            copyingLogs: FakeDiagnosticLogsCopying(answering: .success(())),
            announcing: LiveWorktreeAnnouncements(),
            now: { Date(timeIntervalSince1970: 1_000) }
        ))
    }

    var body: some View {
        NavigationStack(path: $path) {
            if opensFromMacList {
                Text("Macs")
                    .navigationDestination(for: Destination.self) { _ in worktrees }
            } else {
                worktrees
            }
        }
        .preferredColorScheme(.light)
    }

    private var worktrees: some View {
        WorktreeSplitScreen(
            model: sidebar, onPairAgain: {}, settings: { Text("Fixture settings") }
        ) { id, name, _, sidebar, onBackToWorktrees in
            WorktreeDiffScreen(
                worktreeName: name,
                model: ClientViewerModel(
                    worktree: id, macName: "Fixture Mac", repository: repository,
                    commentStore: FakeReviewCommentStore(), pasteboard: FakeReviewPasteboard(),
                    highlighter: FakeSyntaxHighlighter(), copyingLogs: FakeDiagnosticLogsCopying(answering: .success(())),
                    announcing: FakeDiffReadAnnouncing(),
                    onViewedCountChanged: { id, count in sidebar.recordViewedCount(count, on: id) },
                    longWait: .seconds(60)
                ),
                onPairAgain: {},
                onBackToWorktrees: onBackToWorktrees
            )
        }
        .toolbar {
            if !opensFromMacList {
                ToolbarItem(placement: .bottomBar) {
                    Button("Change B") { repository.change(other) }
                        .accessibilityLabel("Change other worktree")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack {
                Text("Live subscriptions")
                    .accessibilityIdentifier("live-probe.subscriptions")
                    .accessibilityValue(String(repository.subscriptionCount))
                ContextAnimationProbe().frame(height: 20)
            }
            .font(.caption)
        }
        .transaction { transaction in
            if ProcessInfo.processInfo.arguments.contains("disable-test-animations") {
                transaction.disablesAnimations = true
                transaction.animation = nil
            }
        }
    }
}

@MainActor
struct WorktreeRepairFixture: View {
    @State private var repository: FakeGranitaRepository
    @State private var sidebar: ClientWorktreesModel
    @State private var pendingRead: AsyncStream<Void>.Continuation

    init() {
        let (read, pendingRead) = AsyncStream<Void>.makeStream()
        _pendingRead = State(initialValue: pendingRead)
        let issue = WorktreeScanIssue(
            target: .worktree(WorktreeID(rawValue: "missing-review")),
            projectID: ProjectID(rawValue: "live-project"),
            name: "Missing review",
            projectName: "Live fixture",
            reason: .staleRegistration,
            lastRead: .never
        )
        let preview = WorktreeRepairPreview(
            approval: WorktreeRepairApproval(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x42))),
            projectName: issue.projectName,
            registrations: ["boiler-check-in", "boiler-reserve"]
        )
        let repository = FakeGranitaRepository(
            liveWorktrees: [WorktreeID(rawValue: "healthy-review")],
            repair: .available(issue, preview),
            beforeWorktreeRead: {
                var iterator = read.makeAsyncIterator()
                _ = await iterator.next()
            }
        )
        _repository = State(initialValue: repository)
        _sidebar = State(initialValue: ClientWorktreesModel(
            macName: "Fixture Mac", repository: repository,
            preferences: LiveWorktreePreferences(),
            copyingLogs: FakeDiagnosticLogsCopying(answering: .success(())),
            announcing: LiveWorktreeAnnouncements(),
            now: { Date(timeIntervalSince1970: 1_000) }
        ))
    }

    var body: some View {
        NavigationStack {
            WorktreeSidebarScreen(model: sidebar, onPairAgain: {}, onOpenSettings: {}) { _, name, _, _ in
                Text(name)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack {
                    if sidebar.state == .loading {
                        Button("Finish fixture read") { pendingRead.finish() }
                    }
                    let approvals = repository.repairApprovals.map(\.id.uuidString)
                    Text("Approved repairs")
                        .accessibilityIdentifier("worktree-repair.approvals")
                        .accessibilityValue(approvals.isEmpty ? "none" : approvals.joined(separator: ","))
                    ContextAnimationProbe().frame(height: 20)
                }
                .font(.caption)
            }
        }
        .preferredColorScheme(.light)
        .transaction { transaction in
            if ProcessInfo.processInfo.arguments.contains("disable-test-animations") {
                transaction.disablesAnimations = true
                transaction.animation = nil
            }
        }
    }
}

private struct LiveWorktreePreferences: WorktreeListPreferences {
    func mode() -> WorktreeListMode { .groupedByProject }
    func remember(_ mode: WorktreeListMode) {}
    func showsQuietWorktrees() -> Bool { true }
    func rememberShowingQuietWorktrees(_ shows: Bool) {}
}

private struct LiveWorktreeAnnouncements: WorktreeReadAnnouncing {
    @MainActor func announce(_ announcement: WorktreeReadAnnouncement) {}
}
