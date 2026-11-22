# Native history window

This implements the already chosen AppKit/SwiftUI direction in `docs/v2-native`,
not a new visual-style proposal. Window layout and information hierarchy follow
`docs/v2-native/UI_DESIGN.md`; the interaction contract in this file stays in
force. It is an isolated development app, not a claim
that missing v1 capabilities were removed from the v2 replacement contract.

The user must identify the history list, preview a selection, and copy it without
interpreting transport internals. Manual capture is explicit; opening a window
does not start clipboard collection, input capture or a network listener.

Use native semantic colors, system Chinese typography and standard controls.
The search/list pane and preview pane establish hierarchy without decorative
cards. Spacing uses 4pt control and 8pt group rhythm; pane padding is 16/20pt.
Body/preview text is 14/15pt with native selection and increased preview line
spacing. System appearance supplies light/dark/high-contrast behavior. SF Symbols
only clarify familiar actions; icon-only controls have accessible names.

The primary action is Copy. Favorites are a menu because reference-only and
offline retention have different consequences. The availability label remains
visible next to the actions. Search and favorite filtering execute in SQLite,
with explicit paging rather than filtering only the first loaded page. Search
results remain while refreshing; initial load, empty results, missing content,
errors, recovery and transient success are distinct states.

Local images expose an explicit Recognize Text action below the main copy/favorite
row, so the minimum-width toolbar stays readable. OCR text appears beneath the
image with its own Copy Text action; normal Copy still copies original formats.
Search can find derived text without changing the immutable source clipboard.
Recognition progress, no text, partial text and failures remain visible; no
background scan starts from window creation or selection alone. Image symbols
keep recognized-text list titles distinguishable from plain-text history.
Finishing OCR refreshes the index/title without taking selection away from a
user who has moved to another row; the old result must not replace its detail.

Window content minimum is 720×480pt, tested at 960×640 and 720×500 in both native
appearances. Keyboard focus starts in search, native selection/copy/paste works,
and Shift-Command-C invokes the history Copy action. High-frequency selection
and search do not add animations. Closing the window releases details and view
controllers; menu bar/runtime/provider ownership is independent.

Errors stay inline and offer retry, diagnostic copy and a stable project feedback
link. Diagnostic text excludes clipboard content and cryptographic identities.
Success disappears after two seconds and does not occupy a permanent row. Do
not add fake device/audio/file actions while their backend is absent. No browser,
WebView, external fonts, image generation or bespoke theme is required here.
