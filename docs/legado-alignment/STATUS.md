# LegadoPro 项目当前状态

更新日期：2026-12-27。本文是独立 iOS Fork 的当前状态入口；历史方案和审计保留原结论，不作为当前缺失清单。默认 Tab 为「探索｜书架｜订阅｜资源库｜设置」，RSS 只从独立订阅 Tab 进入。

## 1. 主线与交付

| 对象 | 已核对状态 |
| --- | --- |
| 当前源码版本 | [LegadoPro 3.0.6（11）](../release-notes/legadopro-3.0.6.md)，App、Widget 和分享扩展共用版本配置 |
| Folder Sync 与精选上游批次 | `c241a4bb`（合入 `a4e9138a..c241a4bb`）：无 iCloud entitlement 文件夹快照同步、两批上游精选修复（Web 登录 Cookie、源变量分离、详情/换源/TXT 导出、书架与历史保护）、RSS 兼容门槛及二进制音频上限/静态请求头快路径回归修复 |
| 隐私与 RSS 日期批次 | `65f1523c`～`0889179d` RSS 日期解析／源内排序、历史隐藏、私密源／分组、临时隐私模式、生物识别锁与后台遮罩，`0a432f1d` 双轮审查加固 |
| 书源与阅读性能批次 | `e130b532`、`848703a5`、`2e20413c`、`dfd5e2bf`、`9c73e69f` 大型书源导入、目录跳章、漫画加载及主线程隔离 |
| Android 固定基准 | `330e606c4d57e08adc056ff8ab7a4132c784da9a`，不自动更新或修改 Android 仓库 |
| 构建产物 | 由 GitHub Actions `build-ios.yml` 从 `legadopro-v3.0.6` 云端编译未签名 Release IPA 并随 Release 发布 |

此前的副文、只读段评和 LoginUiV2 批次于 2026-11-22 从 `8bc647ca` 合入 `main`（合并提交 `81e89c91`）。

## 2. 已进入主线的能力

| 工作范围 | 当前结论 | 详细证据 |
| --- | --- | --- |
| 正则、配置保真、文件型书源、RuleSub | 首批约定范围的自动与用户人工验收已通过并合入；未支持的替换作用域等协议仍明确报受限 | [首批验收](first-functional-parity-batch.md) |
| mainJs 单文件书源 | 导入、保存、导出和函数分流已合入；批次自动与用户人工验收已通过，不代表所有主脚本站点可用 | [mainJs 验收](main-js-source-batch.md) |
| 批量正文 | 下载／预读批量回存、单章回退及取消保护已合入；有固定输入、两代表站点的隔离适配和用户人工确认 | [批量正文验收](content-batch-source-batch.md) |
| 副文 | 文本副文、歌词／弹幕分型回存、原生时间列表及定位已合入；助手自动行为和 UI 验收通过 | [副文批次](sub-content-source-batch.md) |
| 原生只读段评 | 摘要、源段落键、详情、内嵌／独立回复和分页已合入；旧 HTML 标记和网页路径保留；助手自动验收通过 | [只读段评批次](readonly-review-source-batch.md) |
| LoginUiV2 | 书源／RSS 动态表单、`state/error/login/close` 命令和独立凭据空间已合入；旧表单／网页登录保留；助手自动验收通过 | [LoginUiV2 批次](login-ui-v2-source-batch.md) |
| Review 修复 | 声明式规则容错、批量 URL 缓存一致性、任务 ID 与章节变量、原稿保存、后台清理和阅读器刷新所有权已合入 | [Review 验证记录](validation.md#批量正文与缓存-review-修复2026-11-22) |
| 文件夹快照同步（Folder Sync） | 基于系统 Files 授权目录的手动快照导出/恢复、普通 EPUB 租约保护与受限 TXT 证据首开校验已合入；无需新增 iCloud/CloudKit entitlement，双设备真机与 Files picker 仍待实机验收 | [文件夹同步说明](../icloud-drive-folder-sync.md) |
| 上游精选两批修复 | Web 登录 Cookie、源变量分离（含 RSS 遗留对象兼容开关）、详情/换源/TXT 导出、书架未读与可分享文件、浏览器清理等已合入；`45/45` 定向目标本机实测通过 | [第一批](upstream-first-2026-12-25.md) · [第二批](upstream-second-2026-12-25.md) |
| RSS 主流程 | 导入、共享运行时、分类／搜索／分页、规则网页／媒体、状态、源管理和诊断已有分阶段证据；不扩大为全部源可用或发布验收完成 | [阶段计划](implementation-plan.md#4-阶段状态) · [S8 收口清单](s8-release-checklist.md) |

## 3. 最近验证及证据边界

**2026-12-27 集成合入与定向收口回归（`c241a4bb`）**：在 `Reader-Fork-Dev` Debug 与本地 Simulator ad-hoc 签名下，11 项宿主检查、WorkFill UI（1/1）、Folder Sync（`FolderSyncLibraryAdapterTests` 13/13、`FolderSyncTransportTests` 9/9）、`BookSourceRowEntriesTests`（4/4）及本轮上游精选 **45/45 个定向回归目标**全部在本机实测通过；末轮补修（大音频 32 MiB 上限、静态 JSON 请求头快路径、`BookStoreTestSeed` 隔离与 3 处过时/时序测试）后，复测覆盖 101 项核心 Unit、70 项阅读设置与 `DeviceHub.app` 前台 RSS 桥接、31 项登录/共享桥接及 3 项 iOS 26.2 UI 用例均 0 失败。原始全量回归（`a6bccfef`）仍有 68 项 Unit、76 项 UI-A 失败（集中于 Xcode 27.2/iOS 27.2 模拟器无障碍树与 CoreText 基线差异、私有语料缺失及 Fork 主动偏离上游的旧断言），未做整包二次全量重跑，经用户确认接受剩余风险后合入 `main`；真机 Files picker、双设备 iCloud Drive 恢复、iOS 17、Xcode 26.6 及实源仍未在本次实测。详见[验证记录](validation.md#a6bccfef-完整回归与-folder-sync-验收2026-12-27)。

**2026-12-13 隐私保护与 RSS 日期回归**：Xcode 27.2、iOS 27.2 iPhone 模拟器上，18 个测试套件共 188 项通过（0 失败；既有万篇未读数基准按默认配置跳过 1 项），本地化、配置与日志脱敏检查全部通过。真机 Face ID／设备密码弹窗与后台多任务预览遮罩仍待实机验证。详见[验证记录](validation.md#隐私保护rss-日期解析与审查修复回归2026-12-13)。

**2026-12-12 性能回归**：Xcode 27.2、iOS 27.2 iPhone 模拟器上，342 项 Swift Testing、2 项 XCTest 和 8 项界面测试通过。110 本约 133 MB 旧格式书架在后台准备约 7.7 秒，主线程发布约 1 毫秒。307 源刷新和分页的文章写入共 2 次，内容不变时不写。三次主队列最大等待为 112.39、82.56 和 31.03 毫秒，仍需真机 Release 测量。详见[测试命令和测量记录](validation.md#启动阅读搜索与-rss-性能回归2026-12-12)。

**2026-11-22 书源功能回归**：使用 Xcode 27.2（27B52）、`Reader-Fork-Dev` 和动态解析的 iOS 模拟器，选择书源配置、mainJs、批量、副文、缓存、下载、阅读器、段评和 LoginUiV2 共 16 套测试。实际结果：

```text
Test run with 164 tests in 16 suites passed after 48.314 seconds
** TEST SUCCEEDED **
```

命令与日志见 [Review 验证记录](validation.md#批量正文与缓存-review-修复2026-11-22)。副文、段评和 LoginUiV2 的独立 UI 操作属于此前的助手自动验收；本次合入没有重新进行 UI 走查或真实账号操作。合并内容未变，因此复核内容树和既有结果，不重复编译或全量测试。

原始书源／RSS 包、隔离设备、用户数据和本地产物未提交或删除；合入时核对 9,024 个未跟踪文件的元数据及两包 SHA-256 未变。日志、截图和探针仅留本机，不随代码公开推送。

## 4. 仍需单独处理

- **S8／发布门槛尚未全部接受**：当前版本的真机、iPad、最低 iOS 17、VoiceOver、真实账号／受限站点和所需真实 WebDAV 场景，必须逐项保留或补充目标版本证据；不能用模拟器结果代替。
- **段评只读**：发帖、点赞、删除等写动作未纳入本批；歌词／弹幕是有限列表与时间定位，不是全部格式、实时歌词高亮或滚动弹幕引擎。
- **原 Files 文件夹导航限制仍在**：从 Files 根层直接选文件是用户接受的验收绕行，不是故障已修复。
- **其他全项目差异未在本轮完成**：完整替换作用域、Android 整包迁移／跨端进度、完整分类与自动备份、在线书导出／正文编辑、多分组／换源细项、有限 Java/API 缺口、Web/MCP 和 UMD，按需要另立批次；候选及历史依据见 [差距审计](current-feature-parity-audit.md)。
- **视频播放与快进问题分开**：用户已确认真实视频可播放；偶发快进异常仍是单列的小 Bug，不重新报为缺少视频功能。
- **独立评估分支尚未合入**：`eval/reader-engine-upgrade` 为独立阅读引擎升级评估分支，继续保留且不随本轮集成合入 `main`。
- **产品边界不变**：Google/Firebase 和收费限制不恢复；iCloud 按 [ADR-0006](../adr/0006-pause-icloud-for-current-release.md) 暂停，保留实现及数据，WebDAV 保留。Dict、AutoTask/Cron 不做，不增加第二套播放器或无界网页代理。

## 5. 后续执行

先按 [S8 收口清单](s8-release-checklist.md) 和上述剩余事项选择下一个独立任务，以固定输入、实际行为和清晰的验收范围推进；本次状态更新不授权启动新功能。Debug 真机使用现有本地开发脚本，Release 使用手动 GitHub Actions，正式签名／发布仍另行确认。

若后续需要回滚，使用经用户批准的普通撤回提交保留共享历史；不 reset 远端、不强推、不清工作区，也不删除用户数据。
