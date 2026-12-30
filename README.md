# 阅读 Yuedu · LegadoPro

<p align="center">
  <img src="Resources/Assets.xcassets/AppIcon.appiconset/AppIcon_1024_white_no_alpha.png" width="112" alt="Yuedu">
</p>

<p align="center">

**面向中文阅读与网文用户的原生 iOS 阅读器**

以 SwiftUI 与 CoreText 构建，支持 Legado 格式书源、RSS 订阅和多种本地阅读格式。

</p>

<p align="center">
  **简体中文** · [繁體中文](README.zh-Hant.md) · [English](README.en.md)
</p>

<p align="center">
  <a href="https://github.com/DenisZheng/Yuedu-reader/releases/tag/legadopro-v3.0.8">
    <img src="https://img.shields.io/badge/GitHub%20Release-3.0.8-2ea44f?logo=github" alt="GitHub Release 3.0.8">
  </a>
  <img src="https://img.shields.io/badge/iOS-17.0%2B-000000?logo=apple" alt="iOS 17.0+">
  <img src="https://img.shields.io/badge/Swift-6-orange?logo=swift" alt="Swift 6">
  <img src="https://img.shields.io/badge/License-MPL--2.0-blue" alt="MPL 2.0">
</p>

> 本仓库是基于 Yuedu Reader 的独立、非官方 iOS Fork，应用名称为 **LegadoPro**。项目保留原作者版权与许可证声明，独立维护 iOS 功能和发布；不代表上游官方版本或获得上游背书。

## 项目简介

LegadoPro 面向习惯使用中文网络书源的阅读用户，将本地阅读、Legado 格式书源与 RSS 订阅整合在 iPhone 和 iPad 上。阅读页面使用 Apple CoreText 原生排版，支持精细分页、中文竖排、文本选择和朗读同步。

## 主要功能

| 类别 | 支持内容 |
| --- | --- |
| **书源与网文** | Legado 格式书源、规则解析、搜索、书籍详情、章节阅读；兼容能力以项目书源指南和实际站点验证为准 |
| **RSS 订阅** | 独立订阅入口、Feed / Atom / JSON Feed、规则源、分类、搜索、分页、文章阅读、源内排序 |
| **本地阅读** | EPUB、MOBI / AZW3、PDF、TXT、Markdown、CBZ 漫画与有声书 |
| **阅读体验** | CoreText 原生渲染、中文竖排、主题、书签、高亮、笔记、全书搜索与语音朗读 |
| **隐私管理** | 搜索与阅读历史控制、私密书源和分组、临时隐私模式、生物识别锁及后台预览遮罩 |
| **书库与同步** | 本地书库、WebDAV、OPDS、Calibre；通过系统「文件」选择文件夹，可手动备份和恢复本地 TXT、普通 EPUB 书库快照（可选 iCloud Drive）；CloudKit 自动同步仍暂停 |

## 下载

**当前版本：LegadoPro 3.0.8（构建号 13）**

- [GitHub Release 与更新说明](https://github.com/DenisZheng/Yuedu-reader/releases/tag/legadopro-v3.0.8)
- [下载未签名 IPA](https://github.com/DenisZheng/Yuedu-reader/releases/download/legadopro-v3.0.8/LegadoPro-unsigned.ipa)
- [下载 SHA-256 校验文件](https://github.com/DenisZheng/Yuedu-reader/releases/download/legadopro-v3.0.8/LegadoPro-unsigned.ipa.sha256)

当前 Release 提供未签名 IPA。安装到 iPhone/iPad 前需要使用自己的证书和 provisioning profile 完成签名；它不是可直接安装的 App Store、Ad Hoc 或 TestFlight 包。下载后可在文件所在目录运行：

```bash
shasum -a 256 -c LegadoPro-unsigned.ipa.sha256
```

## 文档

- **[简体中文完整说明](README.zh-Hans.md)**：功能细节、构建方法、书源指南和开发文档。
- [繁體中文說明](README.zh-Hant.md)
- [项目当前状态与验证范围](docs/legado-alignment/STATUS.md)
- [3.0.8 更新说明](https://github.com/DenisZheng/Yuedu-reader/releases/tag/legadopro-v3.0.8)
- [3.0.7 更新说明](https://github.com/DenisZheng/Yuedu-reader/releases/tag/legadopro-v3.0.7)
- [3.0.6 更新说明](docs/release-notes/legadopro-3.0.6.md)
- [Legado 书源使用指南](docs/book-source/quickstart.zh-Hans.md)
- [RSS 与功能对齐文档](docs/legado-alignment/implementation-plan.md)
- [iCloud Drive 文件夹快照说明](docs/icloud-drive-folder-sync.md)
- [手动构建未签名 IPA](docs/manual-ipa-build.md)

## 构建

需要 iOS 17.0+、Swift 6 语言模式，以及 Swift 6.2+ 工具链。

```bash
git clone https://github.com/DenisZheng/Yuedu-reader.git
cd Yuedu-reader
open Yuedu-Reader.xcodeproj
```

选择 `Reader-Fork-Dev` scheme。更多构建、测试和签名说明见[完整中文文档](README.zh-Hans.md)。

## 许可证与品牌

源代码采用 [Mozilla Public License 2.0](LICENSE)，第三方组件遵循各自许可证。Yuedu／阅读名称、图标、Logo、截图等品牌素材不包含在 MPL 授权范围内，详见 [TRADEMARKS.md](TRADEMARKS.md) 和 [LICENSING.md](LICENSING.md)。

本项目为独立 Fork。公开再分发时请使用独立品牌，不要暗示上游官方认可。
