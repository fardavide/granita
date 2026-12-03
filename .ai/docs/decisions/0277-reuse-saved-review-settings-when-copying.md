# Reuse saved review settings when copying

Each diff used to start with the built-in opening line. Opening Review started a settings read, so
pressing Copy Review before that read returned could copy the built-in line even after this device
had seen the custom one in Settings.

Start the read when the diff opens. Keep refreshing on entry to Review because Settings can sit
over the iPad diff. The paired connection keeps the latest successful settings in memory for that
Mac across worktrees and route changes. A successful edit updates that copy immediately.

Copy Review uses the settings already available, including an intentionally empty opening line.
Before a successful read or write on a fresh app launch, the built-in settings are available for
immediate copying.
