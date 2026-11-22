# Native devices and pairing window

This follows the existing AppKit/SwiftUI direction, not a new visual style.
Layout and information hierarchy follow `docs/v2-native/UI_DESIGN.md`; every
interaction, default and copy rule in this file stays in force.
The user opens Devices with Command-2 or the menu bar, chooses waiting or a
manual host/port, then verifies the full peer fingerprint through its trusted
screen. Nothing listens merely because the history app or device window opened.

The local fingerprint is always visible. The observed peer fingerprint is
labelled as this connection's fingerprint; the explanation requires an
independent full 256-bit comparison, not a network value copied back to itself.
Fingerprints use system monospaced text and normal native selection. Input
accepts grouped hex; mismatch is inline beside verification and remains visible
across timer ticks until the local value is successfully verified.

Window minimum is 640×500. Content scrolls with native controls; long fingerprints
wrap by groups rather than truncating identity. Semantic colors and native
system Chinese typography follow the history window. No custom theme, motion,
fake connection indicator or unsupported input/data action is shown.

Saved peers expose a separate main-session wait/connect path with its own port.
Only mutual Ready plus a current trust-file check shows Connected; preparation,
waiting, TLS/application verification and closed are separate states. Closing a
window stops unestablished main attempts but preserves an active runtime session.
Explicit disconnect and local unpair stop it first. Clipboard uses its own
negotiated capability and an actual ordered handler; input now has explicit local receive/start/return controls; file-transfer
capability remains absent.

Each connection's clipboard receive toggle starts off. An explicit Send captures
the current supported content, including verified owned publications when the
user chooses to re-share. Arrival creates a history reference; locally verified
content gets Copy, missing content gets Download. Arrival and download never
publish to the system clipboard automatically. A receipt says only that the
peer accepted the reference, not that it downloaded or pasted. Expiry and the
current 1MiB main-download limit are visible beside unavailable items. The
scrolling group retains native controls; diagnostics and feedback stay fixed.

The persistent list means trust is saved locally. It does not say a device is
online or a session is Ready. Local completion explicitly requires completion
on the peer; main session authorization stays separate. Unpair is a clearly
labelled local action with a native confirmation; it closes this owner's peer
resources first, then performs an exclusive durable local removal. It never
claims to delete the other computer's trust record.

Closing this window immediately stops pairing listeners/channels and then awaits
the state owner's cleanup. Pending preparation is fenced so it cannot start
listening after close. Exiting the App also awaits identity/preparation cleanup
and stops main connections. Diagnostics/feedback stay fixed at the window bottom.
No Keychain operation or trust fsync runs synchronously in a UI callback.

Diagnostics/feedback are reachable from every state, and technical errors stay
in bounded diagnostic text. Diagnostics omit full identities, entered
fingerprints, context nonces and clipboard content. Programmatic self-checks
may exercise local actions with known fixture identities; those are not human
out-of-band verification, pointer/keyboard or VoiceOver acceptance.

Input defaults off for each main session. Before connecting, a native Picker
selects the local receiving display; the peer sees its bounded advertised name
and geometry. Local receiving and source control are mutually exclusive. Source
start requests a lease before opening capture; Return and the displayed emergency
chord stop local suppression first, then wait for remote release. Accessibility
and Input Monitoring have distinct Settings links and actionable errors. Display
changes stop the session and require reconnect, without silently resuming a drag.
Automated UI checks verify default denial without starting a global tap; real
TCC/hardware/other-application and two-Mac acceptance remain outstanding.
