# Native devices and pairing window

This page follows the shell and tokens in [DESIGN.md](DESIGN.md), not a new
visual style. Every interaction, default and copy rule in this file stays in force.
The user opens Devices with Command-2, the sidebar, or the menu bar. One Mac explicitly
starts waiting; the other sends a request with its manual host/port. The receiver
gets a native Allow/Reject alert naming the requesting device; the initiator
waits without any second confirmation. No fingerprint is shown or entered.
The alert action binds the exact current pairing context. A name is display
metadata, while the saved cryptographic identity remains the pin for reconnects.
Nothing listens merely because the app or the Devices page opened.

The page is a 272–390pt device list plus a detail pane of at least 430pt inside
the 1000×660pt main window. `DevicesWindowController` is a development/self-check
host only; it is not a second product window. Device names use normal native
text; capability cards show clipboard, input, files, and microphone separately.
No fake connection indicator or unsupported input/data action is shown.

Saved peers expose a separate main-session wait/connect path with its own port.
Only mutual Ready plus a current trust-file check shows Connected; preparation,
waiting, TLS/application verification and closed are separate states. Closing a
window stops unestablished main attempts but preserves an active runtime session.
Explicit disconnect and local unpair stop it first. Clipboard uses its own
negotiated capability and an actual ordered handler; input now has explicit local receive/start/return controls; file-transfer
capability remains absent.

Clipboard sync starts automatically when a paired device connects and both
devices support it. Its capability card shows Syncing, Paused or Unavailable.
Users can pause individual devices; the choice survives reconnects, unlocking
and app restarts. Only new copies are shared. Sensitive items and DeskFuse's own
clipboard publications are skipped, and an incoming download never replaces a
newer local copy. The Clipboard page shows how many devices are syncing.

The persistent list means trust is saved locally. It does not say a device is
online or a session is Ready. Allow triggers the pinned completion exchange
with the peer; main session authorization stays separate. Unpair is a clearly
labelled local action with a native confirmation; it closes this owner's peer
resources first, then performs an exclusive durable local removal. It never
claims to delete the other computer's trust record.

Closing this window immediately stops pairing listeners/channels and then awaits
the state owner's cleanup. Pending preparation is fenced so it cannot start
listening after close. Exiting the App also awaits identity/preparation cleanup
and stops main connections. Diagnostics/feedback stay fixed at the window bottom.
No Keychain operation or trust fsync runs synchronously in a UI callback.

Diagnostics/feedback are reachable from every state, and technical errors stay
in bounded diagnostic text. Diagnostics omit full identities,  context nonces and clipboard content. Programmatic self-checks
may exercise local actions with known fixture identities; those are not human
alert interaction, pointer/keyboard or VoiceOver acceptance.

Input defaults off for each main session. Before connecting, a native Picker
selects the local receiving display; the peer sees its bounded advertised name
and geometry. Local receiving and source control are mutually exclusive. Source
start requests a lease before opening capture; Return and the displayed emergency
chord stop local suppression first, then wait for remote release. Accessibility
and Input Monitoring have distinct Settings links and actionable errors. Display
changes stop the session and require reconnect, without silently resuming a drag.
Automated UI checks verify default denial without starting a global tap; real
TCC/hardware/other-application and two-Mac acceptance remain outstanding.
