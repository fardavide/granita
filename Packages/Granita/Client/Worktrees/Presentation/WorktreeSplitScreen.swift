import SwiftUI

import ClientWorktreesUi
import CoreDiffDomain

/// Design §2's iPad shape for the list this product exists for: a 320pt sidebar, and a detail
/// column that says what to do with it.
///
/// **A screen rather than four lines in the composition root**, and the reason is the reason a
/// `Main` module is exempt from both coverage rows: what is left in one is untested code that no
/// longer looks untested. A split view with an empty state inside it is a screen — it can be
/// photographed, and it is. The root keeps the part that is genuinely wiring: that a paired Mac
/// lands here, over a repository pinned to that Mac.
///
/// **The compact width is branched rather than collapsed, and that was measured.** A split view is
/// documented to fold into its sidebar when the width is compact, so the first build of this screen
/// simply let it — and the iPhone baseline came back with the title, the toolbar menu and *no rows
/// at all*. A collapsed split view inside a navigation stack draws its chrome and none of its
/// content, and this screen is inside one because §5 requires that back returns to the Mac list. So
/// the phone gets the sidebar directly, which is what the collapse was supposed to produce, and
/// both halves are photographed.
public struct WorktreeSplitScreen<Opened: View, Settings: View>: View {

    @State private var model: ClientWorktreesModel
    @State private var selectedWorktree: WorktreeID?

    /// What a chosen row opens. Handed in because the diff screen is another feature's
    /// `Presentation` and this target may not see one — see `WorktreeSidebarScreen`, which carries
    /// the whole argument.
    private let opening: (WorktreeID, String, String, ClientWorktreesModel, (() -> Void)?) -> Opened
    private let onPairAgain: () -> Void

    /// The review's settings, handed in for exactly the reason the diff is: they are another
    /// feature's `Presentation`, and this target may not see one.
    ///
    /// **Presented from here rather than from the sidebar** because the sheet has to survive the
    /// sidebar being a column of a split view on the iPad — a sheet presented by a column is bounded
    /// by that column.
    private let settings: () -> Settings

    /// Whether the settings sheet is up. State rather than a binding: nothing outside this screen
    /// has an opinion about it, and the menu row that opens it lives inside.
    @State private var isShowingSettings = false

    #if !os(macOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    public init(
        model: ClientWorktreesModel,
        initiallySelectedWorktree: WorktreeID? = nil,
        onPairAgain: @escaping () -> Void,
        @ViewBuilder settings: @escaping () -> Settings,
        @ViewBuilder opening: @escaping (
            WorktreeID, _ displayName: String, _ projectName: String, ClientWorktreesModel, _ onBackToWorktrees: (() -> Void)?
        ) -> Opened
    ) {
        // **Pinned in `@State`, and here that is a fix rather than a precaution.** The composition
        // root presents this screen from inside a `navigationDestination` closure, so every
        // re-evaluation of that closure builds a **brand new model that has read nothing** — while
        // the sidebar below has pinned the first one and is the only thing loading it. Held as a
        // plain property, the detail would then resolve a chosen row's
        // name against an empty list and open a screen titled *This worktree*, under a sidebar
        // showing the row that was tapped. Pinning is what makes the rows and their destination one
        // model. The sidebar and the discovery screen pin for the milder version of the same
        // reason.
        _model = State(initialValue: model)
        _selectedWorktree = State(initialValue: initiallySelectedWorktree)
        self.opening = opening
        self.onPairAgain = onPairAgain
        self.settings = settings
    }

    public var body: some View {
        presented
            // **The same sheet on both devices**, presented from here so the iPad's form sheet is
            // centred over the three columns rather than bounded by the sidebar that opened it.
            .sheet(isPresented: $isShowingSettings) { settings() }
    }

    @ViewBuilder private var presented: some View {
        #if os(macOS)
        // The package builds for the host so `make test` can run without a simulator, and no macOS
        // surface presents this screen — `horizontalSizeClass` does not exist on that platform at
        // all, so there is nothing to branch on there.
        twoColumns
        #else
        // Compact is the phone, and it is also an iPad in a narrow multitasking width — which is why
        // the question asked is the width and not the device.
        if horizontalSizeClass == .compact {
            WorktreeSidebarScreen(
                model: model,
                onPairAgain: onPairAgain,
                onOpenSettings: { isShowingSettings = true },
                opening: openInStack
            )
        } else {
            twoColumns
        }
        #endif
    }

    private var twoColumns: some View {
        NavigationSplitView {
            WorktreeSidebarScreen(
                model: model,
                claimsRowTaps: false,
                onPairAgain: onPairAgain,
                onOpenSettings: { isShowingSettings = true },
                selection: $selectedWorktree,
                opening: openInStack
            )
                .navigationSplitViewColumnWidth(WorktreeSidebarView.widthInASplitView)
                // The stock sidebar chrome — translucent material, vibrant selection — rather than
                // the plain list style `List` defaults to. Scoped to this column only, so the
                // compact-width stack (§2's phone shape) keeps the list style it was designed and
                // baselined against.
                .listStyle(.sidebar)
        } detail: {
            NavigationStack {
                // SwiftUI can select a sidebar row while leaving the nested stack at its root.
                // The detail content follows the list selection directly.
                if let worktree = selectedWorktree {
                    openedWorktree(worktree) { selectedWorktree = nil }
                } else {
                    NoWorktreeChosenView()
                }
            }
        }
        .navigationDestination(for: WorktreeID.self) { worktree in
            openedWorktree(worktree, onBackToWorktrees: nil)
        }
    }

    private func openInStack(_ worktree: WorktreeID, name: String, project: String, model: ClientWorktreesModel) -> Opened {
        opening(worktree, name, project, model, nil)
    }

    private func openedWorktree(_ worktree: WorktreeID, onBackToWorktrees: (() -> Void)?) -> some View {
        opening(worktree, model.displayName(of: worktree), model.projectName(of: worktree), model, onBackToWorktrees)
            .id(worktree)
            .onAppear { model.reviewing(worktree) }
            .onDisappear { model.finishedReview(of: worktree) }
    }
}
