# Native DeskFuse UI

This is the v2-native single-window client. Its visual language follows the
shipping DeskFuse app: light gray canvas, white cards, a 212pt translucent
sidebar, a 52pt breadcrumb bar, one blue accent, and restrained motion. It is
not a browser or WebView wrapper, and it does not revive the old v2-native pages.

## Shell

- One `MainWindowController` owns the app. Page navigation items and `Cmd-1`…`Cmd-3`,
  `Cmd-,` only switch pages; they do not open separate feature windows.
- Sidebar groups are 基础 (剪贴板、键鼠共享、远程控制、局域网传输), 扩展 (鼠标、
  麦克风共享、工作流), 配置 (设备), then 设置. Health and the help menu stay at
  the bottom.
- The top bar shows `section > page`; Settings appends its category as a second
  level. The sidebar is sticky; content scrolls independently.
- Default window is 1180×820pt, minimum 1000×660pt. Every split view must fit
  the minimum: reduce pane minimums or collapse a pane instead of clipping.

## Pages

- Clipboard: three panes (groups/lists, history, preview). Grid and list
  presentations, SQL-backed search and kind filters, favorites, lists, image and
  rich-text preview, OCR, copy and Quick Look. Below 900pt the rail collapses and
  a filter menu replaces it; the list and preview remain usable.
- Input: dotted canvas with real desktop thumbnails, arrangement drag, remote
  screen control, participants, and distinct accessibility/input-monitoring
  permission rows. Nothing captures or listens until the user starts.
- Remote control: per-peer workstation that switches the target Mac in a capsule
  toolbar, lays the peer's real displays on the stage, and opens standalone
  remote desktop windows; the same page lists running and installed remote
  applications, each opened in its own window backed by a host virtual display.
- Files: device picker, drop target, immutable-snapshot explanation, transfer
  queue, receive authorization, cancel/download/cleanup.
- Microphone: spatial sonic stage with a segmented receiver/provider switcher,
  co-axial source and destination Mac hardware pedestals (`DeviceProductIconView`),
  a central radial sound-pressure ring with live dB readout during active streams,
  and a compact bottom driver dock whose maintenance popover keeps service actions,
  system paths, and diagnostics out of the primary canvas.
- Mouse: full-bleed dotted stage with physical G502/MX Master photos (`侧面` / `顶部`)
  plus a unified top-down schematic (`按钮布局`, also the primary canvas for generic mice),
  floating callout cards with hairline leader lines and minimalist white anchor dots,
  a per-app profile scope switcher (`所有 App` + `+`), and a bottom floating capsule dock
  for perspective switching, feel/DPI, SmartShift, device info, and profile sync.
- Workflows: list plus step pipeline and run panel; auto rules use a
  trigger → conditions → actions strip. Empty libraries use one full-width
  empty state, not two competing ones.
- Devices: ring network map with the local hub in the center, paired Macs
  spaced around the ring with link-medium and latency badges, eight peers per
  page, and a selected-device inspector. The empty state puts the add-device
  node on the ring.
- Settings: 通用、剪贴板、快捷键、文件、权限、关于与更新、高级. Long paths wrap
  below their label in monospaced text instead of stretching a value row.

## Design tokens

`DesignSystem/DFTokens.swift` is the only source for type, color, spacing,
radius, shadow, metrics, and motion. Pages use `DFType`, `DFPalette`, `DFSpace`,
`DFRadius`, `DFMetrics`, `DFShadow`, `DFTone`, and `withMotion`.
`scripts/check-ui-tokens.sh` rejects semantic font styles, hand-written corner
radii, non-semantic colors, `.borderedProminent`, `Color.accentColor`, and
`.foregroundColor` outside `DesignSystem/`.

- Accent: `#3276F3` light, a lighter blue in dark mode.
- Surfaces: canvas, sidebar, surface, elevated, control. Cards use a hairline
  border and one low shadow; selection uses the accent tint plus a border, not a
  larger font.
- Type: page title 21, title 15, section 12.5, body 13, detail 12, caption 11,
  tiny 10, keycap/mono variants. Numbers use monospaced digits.
- Controls are 32pt; compact controls 26pt. Rows are 34–48pt. Cards use 12pt
  radius, panels 16pt.
- Motion is spring `snappy`/`settle` for selection and disclosure, and page
  fade/ease only. Reduced Motion bypasses `withMotion`.

## Interaction rules

- Prefer direct manipulation over forms: click a screen, a mouse hotspot, a
  capability card, or a pipeline node. Only show a field when a value cannot be
  expressed by a control.
- No fake actions. Missing backend capabilities are absent or explained; they
  are never represented by a dead button that claims success.
- Opening a window does not start clipboard capture, input capture, audio, or a
  network listener. Each direction and each permission is explicit.
- Copy is the primary clipboard action; copy/paste semantics never mutate the
  original item. OCR is explicit and keeps partial/no-text/failure states.
- Errors stay inline with a retry or a feedback entry. Diagnostic text excludes
  clipboard content and identities. Transient success does not occupy a
  permanent row.
- Keyboard focus starts in search on the clipboard page and the history panel.
  Arrow/Return/Option-Return/Escape behavior is preserved in the panel.
- Do not attach `.help` or `.accessibilityHint` to SwiftUI controls in this
  target: on the current macOS build the SwiftUI tooltip bridge crashes while
  hit-testing the window. Icon-only controls carry `.accessibilityLabel`
  instead.

## Auxiliary windows

Migration, virtual microphone components, multi-display layout, and auto rules
use the same tokens and card language as the main window. They center when
presented, have explicit minimum sizes, and keep destructive actions behind a
native confirmation. The menu-bar history panel uses the same row height,
selection tint, primary Copy button, and keyboard contract as the main window.
The file shelf is a 240pt floating panel opened from the status menu or its
optional shortcut in General settings. It keeps local references, shows missing
files, and uses native drag-and-drop; sending uses the Files page transfer queue.

## Verification

```bash
scripts/check-ui-tokens.sh
swift build --target DeskFuseApp
"$BIN/DeskFuseNativeApp" --ui-gallery --developer --evidence-directory /tmp/uinew
```

The gallery renders all main pages in light, dark, and 1000×660, plus screen
layout, migration, audio components, and auto rules. `--ui-preview` opens the
same UI interactively with a temporary history, in-memory identity, and private
pasteboard; it never touches the login keychain or general pasteboard.

These checks prove rendering and build health. They do not replace manual menu,
pointer, VoiceOver, real TCC, real hardware, or two-Mac acceptance.
