# Open iPad worktrees from sidebar selection

The paired Mac’s split view is pushed on the pairing stack. In that position, a tap on a worktree
highlighted its row while the detail still showed *Choose a worktree*. A native test reproduced
this on a landscape iPad simulator and confirmed that the selected worktree’s diff never appeared.

The sidebar and detail now share the selected worktree ID. The detail renders the selected diff
directly, and its *Back to Worktrees* recovery action clears the selection. Compact widths still
push the diff on the existing stack. The iPad test verifies that the diff is visible beside the
sidebar after a tap. CI runs the same test on the phone through its usual UI suite and on iPad in
the required iOS check.
