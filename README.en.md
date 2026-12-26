# DeskFuse

**One keyboard and mouse for the computers on your desk.** Copy text on your Mac, move the pointer across the edge of the screen and paste on Windows. Each computer keeps its own display. Connections are encrypted over your local network. No account required.

[![MITNC-1.1](https://img.shields.io/badge/License-MITNC--1.1-red.svg)](LICENSE)
[![Release](https://img.shields.io/github/v/release/GodD6366/DeskFuse?include_prereleases)](https://github.com/GodD6366/DeskFuse/releases)
[![Downloads](https://img.shields.io/github/downloads/GodD6366/DeskFuse/total)](https://github.com/GodD6366/DeskFuse/releases)
[![CI](https://github.com/GodD6366/DeskFuse/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/GodD6366/DeskFuse/actions/workflows/ci.yml)

[Download](https://deskfuse.godd.cc/#download) · [Watch the demo](https://deskfuse.godd.cc/assets/deskfuse-intro-v3.mp4) · [Help](SUPPORT.md) · [Privacy](PRIVACY.md) · [简体中文](README.md)

[![Watch DeskFuse in action](web/public/assets/deskfuse-intro-v3.jpg)](https://deskfuse.godd.cc/assets/deskfuse-intro-v3.mp4)

## Connect two computers

1. **Install the same [release](https://github.com/GodD6366/DeskFuse/releases) on both computers.** On macOS 14 or later, check About This Mac. Pick the zip ending in `arm64.zip` for Apple silicon or `x86_64.zip` for Intel. Unzip, open DeskFuse and follow the installer to Applications.
2. **Pair your devices.** Join the same LAN, launch both clients and allow local network access. In Devices, choose Add next to the other computer. Approve the expected request on that computer. Pairing joins a network whose members can automatically trust each other. Only join a network of trusted devices.
3. **Move across screens.** In keyboard and mouse sharing, set the computer with your keyboard as controller. Match the display layout to your desk and grant the requested macOS permissions, including Accessibility. Move across the shared edge and try copying a line of plain text.

> **Windows 11 x64 is in beta.** The `DeskFuse-windows-x64-setup.exe` installer has no Authenticode signature. SmartScreen may warn about an unknown publisher. Verify the download source and the checksum in the same release's `SHA256SUMS`. Stop if unsure. See [installation help](SUPPORT.md).

<details>
<summary>Homebrew for Apple silicon on macOS 14+</summary>

```sh
brew trust --cask godd6366/deskfuse/deskfuse
brew tap godd6366/deskfuse https://github.com/GodD6366/DeskFuse
brew install --cask godd6366/deskfuse/deskfuse
```

Skip the first command if your Homebrew lacks `brew trust`. Upgrade with `brew update && brew upgrade --cask deskfuse`. If you tapped the retired distribution repository, run `brew untap godd6366/deskfuse` first.

</details>

## What works together

| Task | Mac ↔ Mac | Mac ↔ Windows 11 x64 (beta) |
| --- | --- | --- |
| Share input | Move between adjacent displays | Either platform can control the other |
| Clipboard | Text, images, files, searchable history and favorites | Start with text and images in both directions. Formats vary |
| Send a file | Save to Downloads without changing the clipboard | Confirm receipt of ordinary files on Windows |
| Remote access | View a desktop or open an individual Mac app in a separate window | Remote desktop in either direction. Use two Macs for individual app windows |

On two Macs, copy a Finder file and paste on the other computer. To stage files instead, shake the pointer while dragging, drop them onto the shared shelf and pick them up on the other Mac.

For Macs and iPads on the same Apple Account, try [Universal Control](https://support.apple.com/en-us/102459). For Linux keyboard and mouse sharing, explore [Deskflow](https://github.com/deskflow/deskflow), [Input Leap](https://github.com/input-leap/input-leap) and [Barrier](https://github.com/debauchee/barrier). DeskFuse focuses on native Mac and Windows clients with clipboard history, file transfer and remote desktops.

## Privacy and support

Read [what syncs and how to revoke trust](PRIVACY.md) before pairing. Starting with 1.0.0, DeskFuse can transfer eligible concealed clipboard items even when they are excluded from DeskFuse history. Check the [release notes](CHANGELOG.md) for your build.

[Discussions](https://github.com/GodD6366/DeskFuse/discussions) · [Report a bug](https://github.com/GodD6366/DeskFuse/issues/new/choose) · [Private security reports](SECURITY.md) · [Roadmap](ROADMAP.md)

## Contribute

For an isolated macOS development build, use an Apple silicon Mac, full Xcode 27+ (macOS 27 SDK, Swift 6.4) and Python 3.11+. The runtime minimum is macOS 14.

```sh
git clone https://github.com/GodD6366/DeskFuse.git
cd DeskFuse
swift build
python3 interop/build-native-dev-app.py
open "artifacts/v2-native/DeskFuse Native Dev.app"
```

[Contributing](CONTRIBUTING.md) · [macOS](docs/v2-native/MACOS_DEV_GUIDE.md) · [Windows](native/windows/README.md) · [Architecture](docs/v2-native/README.md) · [Design](DESIGN.md) · [Releases](docs/RELEASING.md)

## License and credits

Original project material is licensed under [MIT + No Capture 1.1](LICENSE) (`LicenseRef-MITNC-1.1`), a source-available license outside the OSI open source definition. Non-excluded parties may use, modify, redistribute and sell it subject to the terms. Keep the full license and attribution. Covered artifacts remain under the license. See [scope and earlier grants](docs/OPEN_SOURCE.md).

Thanks to [OpenLogi](https://github.com/AprilNEA/OpenLogi) for HID++ references and [Deskflow](https://github.com/deskflow/deskflow) for interaction ideas. See [third-party notices](THIRD_PARTY_NOTICES.md).
