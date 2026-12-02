# Let the iPad comment sheet take keyboard focus

In a landscape iPad running iPadOS 27, opening an inline comment from the worktree diff and tapping
its text field left it unfocused. The separate review note field accepted typing in the same app.
The inline field focused and accepted text when the sheet blocked background interaction. Changing
the sheet to page sizing or enabling background interaction at every detent reproduced the failure.

The composer keeps its 300pt detent and code excerpt. In regular width the system dims the diff
and pauses its interaction while the composer is open. Compact widths keep the scrollable diff
behind the sheet. The native regression taps the editor, waits for the software keyboard, and
verifies that typed text reaches the field.
