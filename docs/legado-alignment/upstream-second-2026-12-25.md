# 上游精选第二批与 Fork RSS 兼容门槛（2026-12-25）

基线 `f03732baa3274abe318e0ffc01640e7b9e496d4b`；上游 `530536f451c4abb18339fbec7acaa14abf43fe51`。第一批 14 个实际移植及其回归见 [记录](upstream-first-2026-12-25.md)。本分支第二批按组移植，未合入主线；与 iCloud Drive 文件夹同步和阅读引擎评估分支独立。

| 组 | 上游提交（按依赖顺序） | Fork 适配结果 |
|---|---|---|
| Web 登录 Cookie | `895475a1` → `9c70277c` → `ce09aac7` → `e5f172c2` → `b8f18a98` → `1c0d88a8` | 引入按页面、域、路径、Secure、过期等条件识别 Cookie；修复超大复制值、冷启动 Cookie 合并及响应更新。保留 Fork LoginUiV2、Cookie 异步持久队列、现有授权边界。历史旧 Cookie 仅修可证明的来源 login header，不自动清除共享 HTTP/WebKit jar，私密书源不参与启动修复。新登录限定于来源配置与登录页面；源规则自定登录 header 的跨目标语义保持现状，不代表完整的每请求 Cookie 安全隔离。旧脏 Cookie 仍可能需重新登录或用户明确清理，真实源需验证。 |
| 源变量 | `583691ad` → `ac37c8c8` → `46220de9` → `f18733fd` | 书源和语音源 `source.put/get` 与 variable/login 字段分离；旧值迁移不覆盖新值；来源配置与私密运行数据保留，异常原文仅在 App 私有存储留存，不进入 Documents 或同步。RSS 采用明确的既有行为兼容开关，下述。 |
| 详情/换源/导出 | `20f988aa`、`c67a99a6`、`3a30b008`、`c460c3ed`、`4db8ae51` | 保留 Fork 现有视图和 BookStore；引入下拉刷新收尾、换名搜源、下载书籍 TXT 导出、未读章节数和后续防空 TOC/误换源/误删除保护。未搬回已删除的上游 AI 文字数据源。导出是显式本地复制，不删下载缓存或原书。 |
| 历史/书架 | `0d0cf60a`、`df856427` | 损坏/不可读历史保留原文件；私密筛选依旧有效；书架多选的可分享文件查找移出主线程，已有批量删除不重复，Mac pin 不引入。 |

本批共 17 个上游候选已适配（`df856427` 仅适用部分，`20f988aa` 按 Fork 详情刷新路径移植）。独立本地实现 HEAD `664e944303822ed05e6308bad5c9d855bf7c91ad`（19 个提交，树 `fed30d669427d79c01aea24f080fb9d5aae2d47a`），原始 SHA 可从独立 cherry-pick 日志及上表逐项追溯。主代理将它与第一批独立实现 `7010e68b8834ddb63a67f788b96729681c200cfe` 真实三方合并，自动合并七个重叠文件（TTS、WebBrowser、五语言），无未解决文本冲突，并逐项检查共享路径，包括以下 RSS 额外适配。

暂缓 `dd3afc1b`：当前 Fork 缺上游 watchdog/ReplaceRuleScript 前置基础，并涉及私有 JavaScriptCore 动态符号，不能为此引入新的私有 API。`ce5e023c`：上游批量移动组的授权模型和 Fork 的私密组认证、显式私密源绑定不一致，暂不迁入。两项分别需要独立方案及定向验收，不是悄悄跳过。阅读引擎升级、Mac target、账号、会员、CloudKit、上游整包 WebDAV 不在本分支。

## RSS：实际受影响面与保护

- 对比固定 Fork：RSS 页面、独立订阅 Tab、源导入/存储、文章列表、分页、iframe/JS 网页、图片、视频、媒体请求、订阅管理和 WebDAV 实现未整包复制或替换。`Modules/Services/RSS/RSSRuntime.swift` 只新增一个 owner 配置的兼容开关。两个 RSS 回归测试文件新增合成变量场景。
- **真实语义变化**：上游修改共享 `LegadoSourceBridge`，原来 `source.put/get` 在 JSON 对象 variable 中读写，改为独立 key/value store；书源已有迁移，Fork 的 RSS 有自己的 `RSSRuntimeState` / `RSSStore`，不是书源的持久化 owner，盲目套用会令旧 RSS JSON 设置读不到。此次主代理新增 `preserveLegacyObjectKeyValues`，只由 RSS runtime 显式启用，JS 无法设置，JS reset 后也保留。RSS 原有 JSON 对象读写（包括 getVariable）及非对象变量回退照旧；书源/TTS 采用分离规则。不修改 RSS 物理数据或做 RSS 迁移。不宣称此历史兼容行为能消除所有 RSS 源脚本内的无界变量增长；后续需单独设计迁移和测试。
- **共享 Cookie/网络风险**：书源 Web 登录、CookieStore、BoundedResponseLoader、SingleWriteHTTPExchange、WebViewCookieMirror、WebFetcher 等变更可能间接影响 RSS。RSS 非持久 WebView 和 `RSSRuntimeState.withCurrentAccess`/`SourceRequestExecutor` CookieJar/授权代际未被替换；owned RSS 请求继续设 `httpShouldHandleCookies=false` 并在代际/认证检查后手动提交 Cookie；共享普通 feed HTTP 请求未改旧有 cookie policy，新增浏览器镜像更新只允许显式 `savesCookies`，不把普通 RSS 响应新镜像到默认 WK store。不自动清空共享 jar；用户已保存的登录仍需真实源复测。历史共享 cookie 架构及显式跨域 source login header 不是本次重新设计，不承诺绝对每站点隔离。
- 新测试 `RSSSharedBridgeTests.rssObjectVariablesKeepExistingBehavior`（当前 runtime）及 `RSSRuntimeIntegrationTests.legacyObjectVariablesPersistAcrossReopen`（隔离 owner 落盘/重开）证明目标：旧 JSON `selected` 保持可读，脚本更新后 JSON 保留 `other`，不误写独立 values；业务测试须由 Xcode CI 运行。CI 扩大到 RSS 共享桥、runtime、Cookie 授权、登录、网页请求/导航/失效、媒体会话、原生网页、WebDAV 等合成回归；不访问用户真实源、不使用其凭据。R265/R267 真实代表源及音视频/iframe 手动验收仍须单独进行。

## 集成验证（Linux 云端）

- Git 合并及 `git diff --check`，五语言 4488 unique keys，各新增 9 个、无新增重复，集合一致（静态正则，官方 Ruby/plutil 仍待 Mac）。
- 23 项本地 Python 检查通过：隐私日志 5/5，Java API 审计 4/4，IPA 打包 14/14。第一批环回 fixture HTTP 4/4 已实测。Fork config 6/9，3 项因无 macOS `plutil` 未能运行；旧反馈配置测试有基线要求已暂停的 iCloud-container-identifiers 的断言，未修改测试来消除问题。
- 固定基线与集成后签名、Bundle ID、Info.plist、entitlements、Xcode project、Package.resolved、原手动 IPA workflow、CloudKit/WebDAV 实现逐字节相同；应用启动仅增加筛除私密书源后的单次书源/TTS login header 修复，CloudKit 仍停用。
- 新独立 workflow `.github/workflows/upstream-selected-validation.yml` 验证严格限定分支，读权限 token，锁定依赖，配置检查/官方本地化、合成 unit+UI RSS/书源/听书/图片回归，保存 log/xcresult；45 个 test selection target 的类/方法已在仓库静态查到，YAML/bash 解析成功。UI fixture 只监听 loopback，搜索范围/元数据顺序使用合成数据。当前 Linux 无 Xcode/Swift/Ruby，iOS 测试和侧载未运行；真正编译、行为结果以该分支最终 SHA 的 CI 为准，不以源码检查代替。

合入其他开发分支（包括文件夹同步）之前，重新检查它们与本分支 `BookStore`、`ReadingPositionStore`、本地化等重叠内容并重跑同一组合测试；不能因单分支通过就推定集成通过。未升级阅读引擎或格式，现有生产主线不动。
