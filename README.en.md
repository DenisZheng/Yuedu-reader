# Yuedu

> This repository is the independent, unofficial iOS fork **LegadoPro**, based on Yuedu Reader. Earlier version [3.0.6 (build 11)](docs/release-notes/legadopro-3.0.6.md) added RSS date parsing and per-feed sorting, privacy controls for search and reading history, private sources and groups, temporary privacy mode, and biometric locking. See the [current project status](docs/legado-alignment/STATUS.md) for verified scope. [3.0.7 (build 12)](https://github.com/DenisZheng/Yuedu-reader/releases/tag/legadopro-v3.0.7) added manual folder snapshot backup and restore for local TXT and regular EPUB books via Files (including iCloud Drive), without a private iCloud container entitlement. CloudKit automatic sync remains paused. [3.0.8 (build 13)](https://github.com/DenisZheng/Yuedu-reader/releases/tag/legadopro-v3.0.8) upgrades the reading engine and improves EPUB recovery. In chapters with complex tables, older bookmarks and highlights may point to different text.

<p align="center">
  <img src="Resources/Assets.xcassets/AppIcon.appiconset/AppIcon_1024_white_no_alpha.png" width="112" alt="Yuedu">
</p>

<p align="center">
  Apple Books-inspired open-source reader for iOS.
</p>

<p align="center">
  <a href="README.zh-Hans.md">简体中文</a> ·
  <a href="README.zh-Hant.md">繁體中文</a> ·
  <a href="README.en.md">English</a>
</p>

<p align="center">
  <a href="https://github.com/DenisZheng/Yuedu-reader/releases/tag/legadopro-v3.0.8">
    <img src="https://img.shields.io/badge/GitHub%20Release-3.0.8-2ea44f?logo=github" alt="GitHub Release 3.0.8">
  </a>
  <a href="https://iosdevweekly.com/issues/751">
    <img src="https://img.shields.io/badge/Featured%20in-iOS%20Dev%20Weekly%20%23751-FF6600" alt="Featured in iOS Dev Weekly #751">
  </a>
  <img src="https://img.shields.io/badge/iOS-17.0%2B-000000?logo=apple&logoColor=white" alt="iOS 17.0+">
  <img src="https://img.shields.io/badge/license-MPL--2.0-blue" alt="MPL 2.0 License">
</p>

> Featured in [iOS Dev Weekly #751](https://iosdevweekly.com/issues/751) — [*From WebView to CoreText: Building a Native EPUB Reader for iOS*](https://yuedureader.com/2026/05/20/from-webview-to-coretext/).

Yuedu is an open-source reading application focused on a high-quality local and open reading experience. One app for EPUB, Kindle files, PDF, comics, audiobooks, RSS, and open catalogs — books are rendered natively with CoreText, not in a WebView.

## Features

| | |
|:--|:--|
| **Formats** | EPUB3 · MOBI / AZW3 · PDF · TXT · Markdown · CBZ comics · Audiobooks |
| **Content** | Local library · WebDAV · OPDS · Calibre · RSS · Sources (Legado format, including video) · Modules · Public-domain libraries (Project Gutenberg, Aozora Bunko) |
| **Discover** | An Explore home you arrange yourself · One search across your shelf, sources, remote libraries and modules · A Book Details page for every work · AI Picks |
| **Reading** | Vertical writing · Full-book search · Text-to-speech · Themes and theme packs · Highlights and notes · Bookmarks |
| **More** | Reading statistics · WebDAV sync · Widgets · iPad and iPhone landscape; manual Files folder snapshots (including iCloud Drive) are available; CloudKit automatic sync remains paused |

## Download

**Current version: LegadoPro 3.0.8 (build 13)**

- [GitHub Release and release notes](https://github.com/DenisZheng/Yuedu-reader/releases/tag/legadopro-v3.0.8)
- [Download unsigned IPA](https://github.com/DenisZheng/Yuedu-reader/releases/download/legadopro-v3.0.8/LegadoPro-unsigned.ipa)
- [SHA-256 checksum](https://github.com/DenisZheng/Yuedu-reader/releases/download/legadopro-v3.0.8/LegadoPro-unsigned.ipa.sha256)

The IPA is unsigned and must be signed with your own certificate and provisioning profile before installation. It is not an App Store, Ad Hoc, or TestFlight package. Verify the download with `shasum -a 256 -c LegadoPro-unsigned.ipa.sha256`.

## Why CoreText, not WebView

Most readers wrap content in a WebView. Yuedu renders every page with CoreText, which gives precise pagination, true CJK vertical writing, frame-accurate text-to-speech sync, and native text selection — at native performance. The full story is in [*From WebView to CoreText*](https://yuedureader.com/2026/05/20/from-webview-to-coretext/).

## Architecture

```
UI (SwiftUI)
  ↓
Reader (CoreText)
  ↓
Parsers (EPUB / MOBI → EPUB / PDF / TXT / Markdown / CBZ / RSS / Audio)
  ↓
Content (Local · Sources · Modules · OPDS / WebDAV / Calibre)
  ↓
Storage (local-first) · Sync (WebDAV; manual Files folder snapshots; CloudKit paused)
```

## Repository layout

| Folder | Contents |
|:--|:--|
| `Modules/` | App source: `Core` (reader engine, parsers, rule engine), `Services` (library, sync, network), `Features` (SwiftUI screens), `SharedUI` (design system) |
| `Targets/` | App entry point, dependency setup, and the iPad shell |
| `Widget/`, `ShareExtension/` | Home Screen widget and share extension |
| `Resources/` | Asset catalog, localized strings (`zh-Hant`, `zh-Hans`, `en`, `ja`, `ko`), and the bundled official modules |
| `Packages/` | Local Swift packages (`CLexbor`, `SwiftSoup`) |
| `Tests/` | Unit tests (`Tests/iOS`), UI tests (`Tests/iOS-UI`), and their fixtures |
| `docs/` | User guides, CoreText docs, release notes, and the layout corpora the tests read |
| `Technotes/` | Design notes and post-mortems |
| `gateway/` | Legacy upstream gateway reference, not connected to the Fork; Firebase functions/configuration and the catalog-publishing workflow have been removed |
| `scripts/` | Simulator, test, localization, and catalog tooling |
| `xcconfig/`, `Configuration/`, `ci_scripts/` | Build settings, the StoreKit test configuration, and the Xcode Cloud script |

## Build

**Requirements:** iOS 17.0+ · Swift 6 language mode · a Swift 6.2+ toolchain for the local packages. CI targets the stable `macos-26` runner's default Xcode; it is not pinned to the developer's local Xcode 27.x. See the [manual IPA build guide](docs/manual-ipa-build.md) for SDK compatibility and validation limits.

```bash
git clone https://github.com/DenisZheng/Yuedu-reader.git
cd Yuedu-reader
open Yuedu-Reader.xcodeproj
```

Select the `Reader-Fork-Dev` scheme and a simulator (or your device). This Fork no longer needs `GoogleService-Info.plist`, Google/Firebase accounts, or purchase entitlements. Device installation requires your own signing configuration. Files folder snapshots use user-selected folder access; CloudKit automatic sync remains paused.

The **Build unsigned iOS IPA** GitHub Action is manual-only (`workflow_dispatch`): no PR or Push builds. It archives a Release device build and produces an unsigned IPA for later signing; it does not publish a release or replace the staged RSS tests. Publicly redistributed forks must use distinct branding and must not imply official endorsement.

## Upstream App Store version

The App Store listing belongs to the upstream Yuedu project. This fork is distributed separately as source code and an unsigned IPA through its own GitHub Releases; it is not the upstream App Store or TestFlight build.

## Documentation

### User guides

- **Sources (Legado format):** [Guide index](docs/book-source/README.md) · [常见症状对照表](docs/book-source/troubleshooting.zh-Hans.md) — import, five-stage validation, rule debugger, syntax cheat sheet, differences from Legado, and symptom→fix troubleshooting.
- **Modules:** [模組開發文件](docs/modules/README.md) (Traditional Chinese) — the JSON format behind lists, search, ISBN lookup, and in-app reading. The built-in official modules use the same format, so they double as examples.
- **Battery SVG templates:** [English](docs/reader-overlay/BatterySVG.en.md) · [简体中文](docs/reader-overlay/BatterySVG.zh-Hans.md) · [繁體中文](docs/reader-overlay/BatterySVG.zh-Hant.md) — template format, dynamic markers, supported SVG subset, and import troubleshooting.
- **Release notes:** [3.0.7](https://github.com/DenisZheng/Yuedu-reader/releases/tag/legadopro-v3.0.7) · [3.0.6](docs/release-notes/legadopro-3.0.6.md) · [3.0.1](docs/release-notes/3.0.1.md) · [3.0.0](docs/release-notes/3.0.0.md) (Traditional Chinese).

### Developer reference

- [CoreText documentation](docs/coretext/README.md) — reader architecture, rendering pipeline, interaction, and vertical writing.
- [UI design guidelines](docs/design.md) (Traditional Chinese) — HIG-native layout, title rules, and the VoiceOver checklist.
- [EPUB compatibility checklist](docs/epub-compatibility-checklist.md) — implementation and regression checklist.
- [Project architecture](Technotes/Architecture.md) — modules, data flow, and technical boundaries.

## Contributing

Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md) for conventions and the PR process.

## License

Source code is licensed under the [Mozilla Public License 2.0](LICENSE). The Yuedu name, app icon, logo, screenshots, and other brand assets are not licensed under the MPL; see [TRADEMARKS.md](TRADEMARKS.md). Versions released before the license transition remain available under the license that applied when they were published; see [LICENSING.md](LICENSING.md).
