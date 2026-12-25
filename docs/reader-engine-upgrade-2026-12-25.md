# LegadoPro 阅读引擎升级工程评估（2026-12-25）

**建议独立升级 BrowserLayout 原生阅读引擎，不直接整仓合并上游、不只改 SwiftPM 版本、不先删旧排版代码。** 本分支仅评估，未移植新引擎、未完成 iOS 编译与真机验收，不满足主线部署门槛。BrowserLayout 仍是原生 Swift/CoreText 排版、绘制和交互，通过 CSS/HTML 解析、布局树、显示列表实现，并非把 TXT/EPUB 整体改为 WKWebView。固定版面 EPUB 和受支持嵌入页仍有专用 WebView 路径；Legado RSS 规则网页保持独立运行。

## 1. 真实源码及 Git 合并试验

| 项目 | 固定值 |
|---|---|
| Fork iOS main | f03732baa3274abe318e0ffc01640e7b9e496d4b |
| CHANG-JUI-LIN/Yuedu-reader 上游 main | 530536f451c4abb18339fbec7acaa14abf43fe51 |
| 实测共同祖先 | dbd255672cf14111f7fdeba8ce8c6bc9e64bb3db |
| Git 双方独有提交 | Fork 84 / 上游 459（不能视为独有修复数，有等效移植） |

隔离 Git clone，补全双方历史并获取确切对象；另 clone 公开 YueduCoreText 包两个 tag。环境 Linux、Git 2.56.1，未装 Swift/Xcode/iOS SDK。本次执行源码读取、三方合并及包声明检查，未运行 APP 或访问用户图书、源配置、证书或设备。

实际命令：

```bash
FORK=f03732baa3274abe318e0ffc01640e7b9e496d4b
UPSTREAM=530536f451c4abb18339fbec7acaa14abf43fe51
BASE=dbd255672cf14111f7fdeba8ce8c6bc9e64bb3db
git merge-base "$FORK" "$UPSTREAM"
git rev-list --left-right --count "$FORK...$UPSTREAM"
git diff --name-status -M "$BASE" "$FORK"
git diff --name-status -M "$BASE" "$UPSTREAM"
git merge-tree --write-tree --name-only --messages --merge-base="$BASE" "$FORK" "$UPSTREAM"
```

最后一项真正执行 Git 三方合并，但不 checkout、不更新任何主线或同步分支 ref；**退出 1**。试验树 cfc46d063631fab1741f007b40ee0ffdb5f701b7（包含冲突，仅证据，不可部署）。计数口径是 diff -M 条目，R 单列；冲突路径取输出首个空行前，冲突类型取 CONFLICT 消息（目录重命名事件可涉及多个路径）。

| Diff -M 条目 | A 新增 | M 修改 | D 删除 | R 重命名 | 总计 |
|---|---:|---:|---:|---:|---:|
| 基点 → Fork | 358 | 382 | 112 | 2 | 854 |
| 基点 → 上游 | 766 | 750 | 102 | 62 | 1680 |
| Fork tip → 上游 tip | 869 | 908 | 451 | 65 | 2293 |

双方改动路径（rename 源/目标均计入）重叠 227；**126 个冲突路径**，102 content、18 modify/delete、6 add/add，另 1 个目录重命名拆分事件。

| 区域 | 上游从基点改动条目 | Fork 从基点改动条目 | 冲突路径 |
|---|---:|---:|---:|
| Modules/Core/ReaderCore | 215 | 18 | 9 |
| Modules/Features/Reader | 99 | 42 | 16 |
| Modules/Services/LibraryStore | 29 | 8 | 2 |
| Modules/Features/RSS | 4 | 20 | 3 |
| Modules/Services/RSS | 1 | 42 | 1 |
| Modules/Core/RuleEngine | 16 | 19 | 5 |
| Modules/Core/BookSource | 23 | 28 | 8 |
| Tests/iOS（含 UI） | 404 | 203 | 19 |
| Xcode 工程 | 3 | 6 | 2 |
| Targets | 27 | 16 | 4 |

上游相对基点实际删除（不含 rename）ReaderCore 47 路径，Tests/ 49 路径。被上游直接删除而 Fork 同期修改的六项：ReaderCore/CoreText 下 ChapterDocument.swift、CoreTextPageEngine.swift、CoreTextPageView.swift、CoreTextPaginator.swift、CoreTextScrollEngine.swift，以及 CoreTextScrollOnlineCacheTests.swift。注意上游 f685b8206 单次变更 234 文件，插入 2502 行、删除 50805 行；PLAN 记载该阶段主动删除 48 个旧排版文件。此统计与整个提交范围的净删文件数不同。

另有实际冲突：ReadingPositionStore、ReaderNavigator、ReaderView+OnlineChapterLoading、ReaderView+SourceChange、ReaderView+Translation、ReaderView/ReaderViewModel、BookStore、ChapterCacheRepository、OnlineReadingPipeline、RSSFeedView/RSSListView/RSSSourceEditSheets/RSSNotificationManager、AnalyzeUrl/CookieStore/JSCoreEngine/LegadoJSBridge/ModernParserBridge、ICloudSyncManager/FirestoreSyncManager、付费/用户/反馈界面、5 语文案、项目与 Package.resolved。没有冲突的自动合并同样不证明语义正确，尤其 Mac target、认证和服务路径。

### 分阶段与单补丁试验

以下更换上游目标、保持共同祖先和 Fork 不变，执行同一 merge-tree 命令。不是实际依次合入。

| 上游阶段 | SHA | 退出 | 冲突路径 |
|---|---|---:|---:|
| 1 EPUB 全新引擎 / 0.45.0 | 0608cd367 | 1 | 115 |
| 2 翻译 / 0.47.0 | b0ae13d64 | 1 | 115 |
| 3 在线切换 | 1dce889db | 1 | 115 |
| 4 TXT 切换 | 89cd14e6b | 1 | 115 |
| 5-6 删除 | f685b8206 | 1 | 115 |
| 5-7b 重命名 | 87c312283 | 1 | 117 |
| 最新 | 530536f45 | 1 | 126 |

另以关键提交自身 parent 为三方合并 base，模拟单补丁摘取到固定 Fork（不是真正 cherry-pick，也不满足依赖闭包）：

| 提交 | 目的 | 冲突路径 |
|---|---|---:|
| 24a5dbc05 | 3-5a 重建旧在线文本 | 1 |
| 2a1ad8206 | 3-5b 书签/划线迁移 | 6 |
| f0c946425 | 3-5c 位置坐标标记 | 8（含 Firestore、BookStore 拆分文件） |
| 1dce889db | 3-5d/3-6 在线切换 | 16 |
| 345d851e1 | 4-0a 双迁移标记 | 3 |
| 89cd14e6b | 4-2 TXT 切换 | 18 |
| f685b8206 | 5-6 删除旧引擎 | 89 |

低冲突不等于可编译。3-5a 仅一文档冲突，但依赖后续 LegacyText、新转接器、BookStore 拆分和包 API。直接摘取删旧引擎则有 89 个冲突，并涉及缺少前置移动的类型文件，不能作为起点。

## 2. 包与实现依赖

从两端工程锁文件与独立 package tag 实物验证：

| 项目 | Fork | 上游 |
|---|---|---|
| YueduCoreText | 0.30.1 / e23db26946f11f4d6b103dea46733b8717de5377 | 0.55.2 / 7e852866696bd117911f48f7db8a9c7c9f370c2b |
| Swift tools | 6.0 | 6.0 |
| Package platform | iOS 17 | iOS 17 + macOS 14 |
| 产品 | YueduCoreText、YueduCoreTextTypography | 不变 |
| SwiftSoup exact | 2.13.7 | 2.13.7 |
| Package diff --no-renames --name-status | — | 46 A、112 M、1 D（Engine/CalcSupport.swift） |

Manifest 最低 iOS/依赖不变不代表行为或 API 兼容。Fork 将 BrowserLayoutConfigInputs 内嵌于 BrowserLayoutPageEngine.swift；上游分文件，并配置 letterSpacesTextIndent、supportedExternalEmbeds、supportedMediaKinds、paragraphSegmenter、textSupplements、textConversion、honorsPageBreaks 等，牵涉字体、段落拆分、翻译原始坐标、媒体、标题。0.30.1→0.55.2 经多次配套 App 提交，**不能只 bump**。Fork 的 CoreTextPageEngine、fallback、OnlineProviderAttributedStringBuilder、TXTLazyAttributedStringBuilder、现有阅读宿主仍在；新 API 与实际路由、位置迁移、测试是一个工程。

最小闭包：保留现有 Fork Xcode targets、Bundle ID、entitlements、独立签名、iOS-only 构建和服务。按阶段只改 YueduCoreText 的 require/lock 与必要 host API，不复制整份 upstream pbxproj / Package.resolved。每阶段编译 Reader-Fork-Dev，实际运行受影响测试；Xcode/Swift 6.2+ 要求来自 Fork workflow，package manifest 或 Linux 静态检查无法替代。

## 3. 分阶段集成路线

依据上游 [legacy-retirement/PLAN.md](https://github.com/CHANG-JUI-LIN/Yuedu-reader/blob/530536f451c4abb18339fbec7acaa14abf43fe51/docs/browser-layout/legacy-retirement/PLAN.md)、[1-9bc](https://github.com/CHANG-JUI-LIN/Yuedu-reader/blob/530536f451c4abb18339fbec7acaa14abf43fe51/docs/browser-layout/legacy-retirement/1-9bc-replaced-content.md)、[deleted-tests.md](https://github.com/CHANG-JUI-LIN/Yuedu-reader/blob/530536f451c4abb18339fbec7acaa14abf43fe51/docs/browser-layout/legacy-retirement/deleted-tests.md)；仅采用阅读器范围，不继承上游产品决策。

| 阶段 | 最小可验证闭包（上游锚点） | 停止/验收条件 |
|---|---|---|
| E0 基线/包兼容 | 固定现有 EPUB/TXT/在线/Markdown、分页/滚动/纵排/固定版式基线。0.30.1→0.45.0 对应 EPUB API（0608cd367）；若跨度太大按 0.31–0.34、0.36–0.45 成对适配 App 与包。保留旧引擎黄金测试。 | 同 SDK/字体/输入/主题，精确依赖与 Reader-Fork-Dev 测试通过。不引入 Mac、认证或付费。 |
| E1 EPUB/布局原语 | CSS media、浮动、横直排、表格、矢量 SVG/MathML/媒体嵌入；EPUBBrowserLayoutResourceAdapter、字体 resolver/display list/host；标题、气泡、整章翻译（97cefd0f4/34b5e0d93/b0ae13d64，0.45→0.47）。 | EPUB 分页和滚动/纵排，选区/书签真实原文锚点，固定版式/媒体不回归。失败明确显示，保留旧布局对照。RSS 独立。 |
| E2 在线基础及迁移 | 3-2 7fcfe4d15 pending、重排与缓存；3-3 f77104c11/f7a3e74d2（0.48/0.49）、OnlineChapterHTML、OnlineBrowserLayoutResourceAdapter、BrowserChapterAdditions、原文重建及 LegacyText/LegacyBookmarks/LegacyPosition、ReadingPositionStore CAS、ReaderNavigator、OnlineBookSourceSwitch/ShelfVersionSwitch。适配 Fork BookStore，不搬 Firestore/CloudKit 同步调用。 | 尚留旧排版时黄金对照旧字串→新字串，真实段落锚点验证。待下载/不匹配不落盘。Fork 在线缓存与 Legado 规则、headers/Cookie/JS、段评、换源回归过关才切路由。 |
| E3 在线/Markdown/TXT 切换 | 1dce889db/3-6 修复，4-0a/b/c 345d851e1/a61787ca3/627f3ebca，4-0d b46b26460 性能，4-1 15a7cd9dd Markdown，4-2 89cd14e6b TXT。适配 ChapterTextSource、MarkdownChapterHTML/TXTChapterHTML、资源转接器、青空 ruby、替换规则。 | 每种格式独立切换；两种迁移顺序、旧 stamp、缺索引、crash-replay、分页/滚动/定位、切源/朗读、缓存并发实测通过，再默认新引擎。 |
| E4 退役旧引擎 | 5-1 5d94ae800 旧 TXT 字串重建；5-2 4b504488a 进度；5-3a/b a74234955/ef6e8a392，先测试后宿主；5-4 34dd41b3b 渲染器；5-5 388210d79 预览；5-6 f102c178 先拆六个共用类型、0.50.1/0.51.0，再 f685b8206 精选删无调用路径；5-7a/b 36331dca6/87c312283 仅纯搬移/改名最后做。补齐 0.55.2 相应后续能力。 | 引用图确认无遗留运行路径，先分类和补回被删测试。实际迁移、CI、真机阅读通过后才删旧代码。 |

上游 3-6 尚保留旧 CoreText 对象作 delegate / scroll 底座；不能跳过 5-2 至 5-4 直接删除。以上是功能依赖闭包及阶段门槛，并非宣称挑若干 SHA 就闭合。每阶段以独立补丁和实测确定下一步，不为消除文本冲突而扩大改动。E0–E3 未通过即暂停破坏性迁移。

## 4. 持久化与阅读坐标

Fork 当前 JSONFileReadingPositionStore.StoredPosition 和 ReadingPositionSyncItem 保存 spineIndex、charOffset、translationOffset、countsPictures、textVersion；新引擎 OffsetSpace.browserText = 1（Models.swift），未标记为旧坐标（某些未迁移格式已有兼容原文坐标）。分段、标题、图片计数、ruby、评论、替换规则可能改变字符位置，**同 SHA-256 文件不保证 charOffset 语义相同**。

- LegacyText 从真实旧建构器读法重建，维护 legacy↔engine 映射；LegacyPosition.convertSavedPosition 处理章首/章尾、清除不再有效的 translationOffset。来源不可用/无法校准必须保留待处理，不能称已迁移或将默认 0 写回原记录。
- 新 ReadingPositionStore 增加独立 txtIndex / offsetSpace stamp，local sidecar <bookId>.txt-place.json 记录原位置与转换，CAS 防读者同时修改。仅读旧位置转换不产生新跨端进度，实际阅读保存才标新坐标。保留 countsPictures/textVersion；未知必需坐标、版本、book UUID、正文 revision 或 index 指纹拒绝写入/ack。
- TXTReaderIndexMigrationService 的 journal v3 保留 original stamp/revision，支持已有 v1/v2 journal。旧 TXT 有 journal 先重放/核对索引/书签，再完成分章映射，根据原 stamp 重建 legacy→browserText（真实引擎原文可用才进行）。如果已经 browserText，重新分章按 browser text 映射；两类转换必须互相保留 stamp，不能重复转换。两种顺序、崩溃重放、并发修改均测试。
- LegacyBookmarks/BookStore+LegacyBookmarks：保持书签/划线 UUID、spine 和真实上下文；在 same revision 内映射，冲突及无法映射保留，不因新 stamp 过滤永久隐藏旧书签。实际重开正文选定段落，不能以书架百分比代替。
- ChapterTextSource 按格式从本地/缓存章节读原文；全书搜索/AI 不基于有限 layout cache，不偷跑网络下载。朗读需按实际布局原文、稳定段落、reader generation 控制高亮/续播，双语/仅译文不漂移原始坐标，直排及切章切源旧 callback 不应污染新会话；保留 Fork 的 HTTP TTS/取消修复。
- ReaderView+SourceChange、OnlineBookSourceSwitch、ShelfVersionSwitch、ChapterRenumbering 将不同来源的 TOC index 重映射，不能把旧源 offsetSpace 直接用于新内容。保留 Fork sourceKey/缓存归属、取消代际；目标 TOC/正文 revision 未验证时不修改旧位置和书签。

### 与独立 iCloud Drive 文件夹同步分支的联动

当前开发分支 18f5c48（通过该精确 GitHub ref 读取）：FolderSyncBook 具备 assetSHA256、byteCount、ReadingPositionSyncItem，可选位置；FolderSyncTransport 使用 LegadoPro-FolderSync-v1 和独立 format envelope；restoreFolderSyncItem 当前拒绝 textVersion 非 nil，根据已有位置区分冲突/兼容与应用结果。它是旧 Fork 阅读坐标 schema，不属于本评估基线。

升级采用**独立 v2 命名空间及 schema**，或经过验证的可逆 v1 输出投影（不能假设对所有坐标可行）。独立 envelope 在 payload 解码前读兼容版本，识别较新版本绝不当空目录。位置记录包含内容 SHA-256、书 UUID、原文版本、offsetSpace、txtIndex/索引 fingerprint、countsPictures、原文锚点。读 v1 先校验正文 revision、必要时恢复并验证 TXT index，再迁移坐标，成功前保持原 v1 快照和本机原记录、不 ack。旧客户端离线仍可能产生 v1，但不得写 v2。选择已验证旧快照可恢复，不覆盖旧目录。显式“替换本机进度”仍要求同正文及兼容坐标；冲突保留并有逐书回执。不改现有 WebDAV，不恢复 CloudKit 或复用原 CloudKit shadow。

测试同一 TXT bytes 因标题/ruby/CRLF/规则产生不同 coordinates、两个同 bytes 书 UUID 独立进度、v1/v2 混用且离线旧 writer、未知新版 payload 和 provider pending 不 bootstrap、未知 stamp 拒绝、新版恢复旧快照、emoji/组合字边界、两种索引/坐标转换顺序、单项保存失败与重复恢复幂等、重开正文精确标记。此为未来架构联调验收，不宣称当前同步分支已经支持 v2。

## 5. Fork 特有功能安全边界

- 保持 Release com.deniszheng.legadopro、Debug dev.denis.readerfork.dev、App Group、Widget/ShareExtension、签名及 WebDAV。继续 CloudKit disabled；禁止恢复 GoogleSignIn、Firebase/Firestore、会员订阅/StoreKit 正版后台和上游签名。上游 Mac target 独立，不随包新增平台导入。
- RSS 独立：保留 RSSStore 唯一 owner、RSSFeedRefreshService、SourceScriptHost/BookSourceSession、ModernRuleEngine、AnalyzeUrl、CookieStore 及现有请求、安全/隔离策略。OnlineChapterHTML 与 EPUB 中 script/iframe/audio/video 嵌入是电子书布局路径，不得改写 RSS 规则网页/JS/iframe、referer/cookie、分页/media、R265/R267、独立订阅 Tab。上游源码涉及书源/HTTP/TLS 或登录的修改另行逐项审核。
- 新 Browser resource adapter 与 Fork 认证、headers、缓存、图片 decode、媒体接线一致。pending 与空/失败明确分开，换源、关闭和取消旧请求不能持久化过期结果。新引擎迁移不顺带加入新远端服务或拓展权限。

## 6. 验收矩阵与现有证据限制

上游 PLAN 记录 36 本/567 EPUB 章全新引擎、legacy fallback 0、全书达标（p57-final）。旧基线 33 本/519 章，426 章新引擎平均 93.6、93 章旧引擎平均 73.3；语料、scorer/WebKit 环境不同，不应直接算提升。上游 iOS 27.2 合成 30,000 章、20MiB TXT 优化版本自报旧/新首屏 24/10ms、连排 40 章 217/232ms、内存增量≤7MB。均为上游报告，**非本 Fork 验收或性能实测**。deleted-tests.md 有 147 个 ### 小标题、123 行含 NOT COVERED（含说明行，非独立测试数）；缺口如 TXT 标题上距、inset 缓存、TSan、段评链接/空白命中、高亮背景跨片、在线字体和远端传输必须逐条判断用户仍依赖的真实行为并补测。

| 范围 | 自动化及真实行为验收 |
|---|---|
| 包/编译 | 锁文件只包含预期依赖改动；指定 iOS 17 可用性，Reader-Fork-Dev 实测 Swift Testing/XCTest（拒绝 0 tests）；现有手动 IPA 和配置/签名检查。 |
| EPUB fidelity | 固定许可安全 fixture、同 SDK/字体/视口/输入/主题，前后相同样本分别测分页、滚动、纵排。表格/flex/float/media query/SVG/ruby/固定版式覆盖；参照上游每本≥80、章节≥60 门槛，记录每章 fallback/错误/差异。 |
| 在线/TXT/Markdown | 纯文本/HTML、青空文库、长章、图片/评论、加载中、关闭/换源/规则变化重排；适配 LegacyOnlineTextTests、LegacyOnlinePositionTests、LegacyOnlineBookmarksTests、LegacyMarkdownTextTests、LegacyTXTTextTests、TXTReaderIndexMigrationTests，均用可重复黄金 fixture。 |
| 持久化/同步 | 旧位置、书签、划线、双 stamp、journal replay、同 UUID 不同内容、同内容不同 UUID、新旧 schema、rollback 保护；真实重开正文段落，不污染用户库。 |
| 朗读与交互 | 分页/滚动朗读、高亮、续播、直排、翻译原文坐标、换源取消；书签/选择/搜索/链接/段评，字体/主题。 |
| 性能 | 合成 20MiB/30,000章 TXT、100KiB 单章、300章、50在线章；多次测冷读首屏、跳章/连排40、RSS峰值、滚动、缓存和关闭取消。同优化级别及设备前后对比，稳定回退>10%先定位，不宣称上游数值。 |
| 设备/安全 | iOS 17 与当前目标 iOS 的 iPhone/iPad 真机；实际 build、签名、侧载启动、文件权限、Widget/Share 分开核验，独立 WebDAV/iCloud Drive 选择授予/撤销测试；AuthAndICloudConfigurationTests、现有配置/IPA、RSS 静态 fixture 与已约定代表源实测。不用真账号/私有源数据作 CI 输入。 |

在有 macOS/Xcode CI 时执行（未来迁移阶段示例，当前评估未包含上游新增测试，不能执行不存在的测试并声称通过）：

```bash
bash scripts/sim.sh doctor
export DEVELOPER_DIR="$(bash scripts/sim.sh xcode)"
export YUEDU_DEST="$(bash scripts/sim.sh dest)"
export YUEDU_SCHEME=Reader-Fork-Dev
bash scripts/xctest.sh -- -only-testing:'yuedu appTests/LegacyOnlinePositionTests' -only-testing:'yuedu appTests/TXTReaderIndexMigrationTests'
ruby scripts/check_localizations.rb
git diff --check
```

按每阶段实际变更选择回归测试与包测试，记录前后真实结果；正式未签名 IPA 后另验有效签名，不安装、覆盖用户现有 App 或数据。CI 绿色不等于真机及侧载通过。

## 7. 当前产物、回滚及停止条件

隔离评估分支仅新增本文件。未 cherry-pick、未删旧引擎、未升级 package、未改 Xcode/签名/产品配置；未提交无法验证的 APP 骨架。后续 E0→E4 各自按可验证闭包提交，并保留原文/原始位置记录及旧 snapshot，源数据不覆盖。若迁移失败停止于已验收阶段；正式使用新坐标前备份书架/原文/版本化进度，不直接同步活数据库。旧版不能盲目降级读取新坐标。只有实际迁移、CI 与签名/真机阅读验收全部通过，才能另行合入主线。
