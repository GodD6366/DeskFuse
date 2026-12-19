# DeskFuse

DeskFuse has its own application identity, protocol and data directory. First launch offers an optional clipboard history import, followed by a separate option to trash the previous app while preserving its data. Previous protocols are not supported. The target release repository is `GodD6366/deskfuse-release`. Until the first public release, the download and Homebrew instructions below are release preparation, not available installers.

[中文](README.md) · [Contributing](CONTRIBUTING.md) · [Design](DESIGN.md) · [Releasing](docs/RELEASING.md) · [Native Architecture](docs/v2-native/README.md)

A macOS-first native desktop collaboration app (Swift 6 + SwiftUI): sync clipboards, transfer files, stage and drag out files, and optionally share one keyboard and mouse or view remote screens between trusted devices. The native interface and interaction contract lives in [DESIGN.md](DESIGN.md).

> **Repository state**: `main` holds both the macOS native implementation (v2, macOS 14+) and the native Windows 11 client (C++23 protocol core + WinUI 3), shipping signed and notarized macOS builds from `0.9.0`. The v1 Rust/Go sources and legacy release entry points are archived on the `v1-mygo` branch. Start from the [native development guide](docs/v2-native/MACOS_DEV_GUIDE.md).

> Released builds: GitHub ships macOS arm64, macOS Intel and Windows x64 installers. The Windows x64 client is Beta and its installer is not Authenticode-signed yet, so the first run shows a SmartScreen "unknown publisher" prompt; a passing build is not two-device acceptance.

## What it does

- A two-step first-run setup: guided system permissions first, then feature defaults. Clipboard and keyboard/mouse sharing start on; mouse buttons and microphone stay off, and every feature has a demo animation. It also runs on an existing installation until that Mac completes the current setup.
- Discover or manually pair trusted devices over IPv4; connection state and blockers stay visible. Permissions are requested on demand after setup.
- Sync text, images and native clipboard formats; history groups by type and supports manual lists.
- One file transfer page with a send area, the transfer queue and phone QR sharing; files transfer on demand, names and folder structure are preserved, and the history cache has a size limit and cleanup receipts.
- A shared file shelf: shake while dragging a file to open the shelf on the computers sharing your mouse and keyboard. Drop files in on one computer and drag them out on another, or send them directly to a device’s Downloads folder.
- Keyboard/mouse sharing workspace: real display layout, device activation, permission state and emergency reclaim; paired online Macs join automatically.
- Remote control workspace: switch the target Mac in one page, preview its real display layout and open a remote desktop window, or pull a remote application into its own local window; hardware video codecs carry the screen while mouse, keyboard, scrolling and system shortcuts act on the remote Mac.
- A health indicator in the sidebar footer summarizes anything that needs attention, and errors stay until handled or dismissed.
- Workflows are an advanced feature, off by default and enabled from Settings → Advanced.

Behavior is defined by the [native architecture guide](docs/v2-native/README.md), [protocol specification](docs/v2-native/PROTOCOL_SPEC.md), and [domain glossary](docs/v2-native/GLOSSARY.md). The legacy v1 implementation is preserved on the `v1-mygo` branch.

## Remote control over Tailscale

1. Connect both computers to a tailnet that permits communication between them, then open DeskFuse. Sign in through the Tailscale app.
2. Open **Devices → Add Computer → Tailscale** to find the local address. Enter the other computer’s [Tailscale IPv4 address](https://tailscale.com/docs/concepts/tailscale-ip-addresses) and choose **Find**. Approve first-time pairing on the other computer, or choose **Connect** for a paired computer.
3. Select the computer and display in **Remote Control**. Automatic pointer crossing still follows the existing same-desk rules. If discovery fails, check that tailnet policies and firewalls allow DeskFuse discovery on UDP 47652 and dynamic ports for pairing, the main session and data transfers within the tunnel.

With clipboard sync enabled, plain text syncs automatically. Images, rich text and files arrive as references with any available inline text. On Mac, press ⌘V to fetch and paste with keyboard event access. On either platform, choose **Download and Copy** on the Clipboard page, then paste when ready. The Windows clipboard panel also offers this action. File clipboard sharing must be enabled on both computers. Keep the source online and copy again if the offer expires.

## Compared with macOS Continuity and Deskflow

| Feature | macOS Continuity | Deskflow | DeskFuse |
| --- | --- | --- | --- |
| Keyboard/mouse crossing | ✅ same Apple Account only | ⚠️ screen positions cannot be freely arranged | ✅ |
| Clipboard sync | ✅ relies on iCloud, often unstable | ⚠️ basic text and small images only | ✅ |
| File transfer | ✅ AirDrop | ❌ | ✅ folders supported |
| Staging shelf | ❌ | ❌ | ✅ |
| Clipboard history | ❌ | ❌ | ✅ cross-device sync, image content search |
| Encrypted transport | ✅ | ✅ TLS | ✅ QUIC |
| Open source | ❌ | ✅ GPL-2.0 | ❌ Private source |

Sources (2026-09-15): [Apple Universal Control](https://support.apple.com/en-us/HT212757), [Universal Clipboard](https://support.apple.com/en-us/102430), [Deskflow](https://github.com/deskflow/deskflow) (drag-and-drop removal in [#8459](https://github.com/deskflow/deskflow/issues/8459)).

## Platforms

| Platform | Status |
| --- | --- |
| macOS 14+, Apple Silicon | Primary target (v2 native): arm64 app package (zip); DMG kept for older clients |
| macOS 26+ | Native Liquid Glass for navigation and actions; standard materials on older systems |
| macOS 14+, Intel Mac | x86_64 app package (zip) and DMG are released; behavior and device acceptance are tracked separately from arm64 |
| Windows 11 x64 | Beta: the native client and installer ship with each release; the installer is unsigned, and installation, input sharing and device acceptance are tracked separately |
| Linux | Not a first-release target |

## Download and install

Downloads: [GitHub Releases](https://github.com/GodD6366/DeskFuse/releases) or the [website](https://deskfuse.godd.cc). v0.7.0 and earlier installers stay in the retired [release repository](https://github.com/GodD6366/deskfuse-release/releases).

### Homebrew (macOS 14+, Apple Silicon)

```sh
brew trust --cask godd6366/deskfuse/deskfuse
brew tap godd6366/deskfuse https://github.com/GodD6366/DeskFuse
brew install --cask godd6366/deskfuse/deskfuse
```

Run `brew trust` once (skip it on older Homebrew without the command). If you tapped the old release repository, run `brew untap godd6366/deskfuse` first and tap again as above. The cask pins the matching app zip SHA-256. Uninstall with `brew uninstall --cask godd6366/deskfuse/deskfuse`, then `brew untap godd6366/deskfuse` if unused.

### Updates

Public GitHub packages check GitHub Releases (including prereleases) in Settings → Updates. An installed Developer ID build downloads `DeskFuse-<version>-arm64.zip` and replaces `/Applications/DeskFuse.app` in place, entering the app directly without the install window. Builds without that stable signature download the same app package and follow the install window. Homebrew installations can also run:

```sh
brew update && brew upgrade --cask deskfuse
```

Internal signed packages continue using trusted LAN automatic updates. A public package replaces the installed app the same way, but trust is Developer ID plus SHA-256 rather than the LAN manifest. Older builds that cannot install the app zip need one update through Homebrew or a manually downloaded DMG; those builds only recognize the DMG, so releases keep publishing it.

### Download the app package

1. Download `DeskFuse-<version>-arm64.zip` or `DeskFuse-<version>-x86_64.zip` for your Mac, plus `SHA256SUMS`, `release.json`, and `build-info.json` from the same release, then run `shasum -a 256 -c SHA256SUMS`.
2. Open `DeskFuse.app` inside the zip. The install window copies it into Applications; run only one instance per device. A copy that is already in Applications opens directly and does not show the install window.
3. Allow local network access when prompted; input sharing also needs Accessibility permission, a trusted LAN session, enabled devices and a valid display layout.

Already shipped clients still use `DeskFuse-arm64.dmg` / `DeskFuse-x86_64.dmg` from the same release. Those older clients only recognize the disk image, so releases keep publishing it; Homebrew and the website both use the app package.

GitHub prereleases built with Apple credentials are Developer ID signed and notarized, and should open normally. Never disable Gatekeeper or SIP. Older ad-hoc builds may still be blocked: use the system's “Open Anyway” option, or `sudo xattr -rd com.apple.quarantine "/Applications/DeskFuse.app"`. Maintainer credentials: [notarization secrets](docs/NOTARIZE.md).

## Build from source

`main` is a single SwiftPM package at the repository root. Requires an Apple Silicon Mac, full **Xcode 27+ (macOS 27+ SDK, Swift 6.4)** and Python 3.11+; Command Line Tools alone are not enough. The runtime target is macOS 14+; the only dependencies are system frameworks and the repository-pinned libopus.

```sh
git clone git@github.com:GodD6366/DeskFuse.git
cd DeskFuse
swift build
swift test --no-parallel
python3 interop/build-native-dev-app.py
open "artifacts/v2-native/DeskFuse Native Dev.app"
```

`swift test` runs loopback TCP/QUIC suites that own real sockets and deadlines, so it always runs with `--no-parallel`. The development app builds an isolated `cc.godd.deskfuse.v2.development` bundle, ad-hoc signed, version `0.0.0`; it never installs or publishes and keeps data and Keychain separate from the installed v1 app. `--lan` adds a signed zip; `--auto` signs and installs to Applications for local iteration. See the [native development guide](docs/v2-native/MACOS_DEV_GUIDE.md) for every flag and the acceptance boundaries.

## Layout

```text
Package.swift       SwiftPM manifest: app, CLI, workers and helpers
DeskFuseCore/       Protocol, identity, pairing, transports (TCP/QUIC), input, storage, migration
DeskFuseAppSupport/ History, clipboard, audio, updates, remote control, Finder paste and app services
DeskFuseApp/        SwiftUI/AppKit menu bar item, windows and DesignSystem
DeskFuseCLI/        Local `deskfuse` CLI entry point
DeskFuseOCR*/       On-demand local text recognition worker
DeskFuse*Helper/    HID recovery and update helpers
COpus/ CSQLite/ CAudioRing/  Pinned C dependencies (libopus sources live in third-party/opus)
Tests/              Swift Testing regressions and audio/web tests
DESIGN.md           Native UI design system and interaction contract
resources/          Source SVG, bundle metadata, icons, mouse and microphone assets
scripts/            Development, checks, asset generation and release tools
docs/v2-native/     Native architecture ADRs, protocol draft, glossary and macOS dev guide
web/ Casks/         Product site (with the update mirror) and the public Homebrew cask
.github/            CI, Pages, release workflows and dependency updates
```

`target/`, `dist/`, `artifacts/`, `.build/` and historical designs are not part of the public source.

## Known limitations

- The v2 implementation on `main` has no two-device acceptance yet and cannot replace the installed client; released builds are still v1.
- Two-device behaviour is only proven on real hardware: CI passing says nothing about clipboard, edge crossing, file transfer or self-update acceptance.
- The Windows installer is unsigned, so the first run needs "More info > Run anyway" in SmartScreen; Windows device acceptance is tracked separately.
- Native Finder paste, drag-out, permission changes, Wi-Fi input crossing and real two-device behavior cannot be replaced by CI.
- GitHub CI does not sign LAN update payloads; the coordinator build supports automatic macOS LAN updates, and older versions need one manual base install, see [RELEASING.md](docs/RELEASING.md).
- Logs contain metadata, state and hashes only; check attachments before filing issues and never upload clipboard contents, device keys or credentials.

Report vulnerabilities according to [SECURITY.md](SECURITY.md).

## Acknowledgments

- [OpenLogi](https://github.com/AprilNEA/OpenLogi) (MIT/Apache-2.0, © AprilNEA): DeskFuse's Logitech HID++ mouse support references its feature addressing, device compatibility list, and battery/SmartShift protocol notes; DeskFuse uses its own implementation, see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- [BlueSync](https://github.com/deskflow/deskflow): interaction behavior reference.

## License

Current source is maintained privately. Previously published versions retain their original [MIT](LICENSE-MIT) / [Apache-2.0](LICENSE-APACHE) licenses; new original code is covered by [LICENSE](LICENSE). Dependencies and third-party assets retain their own licenses; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
