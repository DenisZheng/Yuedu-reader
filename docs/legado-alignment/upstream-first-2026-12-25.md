# 上游精选第一批，2026-12-25

## 范围与基线

- Fork `f03732baa3274abe318e0ffc01640e7b9e496d4b`，分叉上游 `CHANG-JUI-LIN/Yuedu-reader` 固定 `530536f451c4abb18339fbec7acaa14abf43fe51`，共同祖先 `dbd255672cf14111f7fdeba8ce8c6bc9e64bb3db`。自上次精选评估 `738afbd5` 起上游 263 提交。
- 只移植以下 14 个上游提交，保留源作者及 `cherry picked from commit` 记录，MPL-2.0 源码路径不变。没有整体合并，不改变 RSS 独立订阅 Tab、私有源、持久格式、CloudKit 停用、WebDAV、签名、构建与依赖。局部缓存清理按既有漫画缓存入口，未触及书籍原件和阅读进度。

| 上游 | 本地应用提交 | 功能 |
| --- | --- | --- |
| `762f2411` | `edbc066a` | 阅读卡片图标与文字对齐 |
| `25e3a8cf` | `6f7d92db` | 动态主题色常量保留响应 trait |
| `43dfa56d` | `06a147dc` | 书源管理键盘与工具栏 |
| `b759e687` | `4879996c` | 漫画双向预取 |
| `d63ad37d` | `9d6a6a7f` | URL 导入一次解析、后台执行 |
| `2063589d` | `5be62d08` | 网页转码后台清理与预编译表达式 |
| `1399c130` | `0dbbb3fe` | 转码时捕获原始页面 URL |
| `af9cad2c` | `91dcfd75` | RSS/书源不能误导入语音源 |
| `596ed485` | `82bc5775` | 搜索范围搜索过程中确认按钮可用 |
| `f15a6209` | `65df618d` | 漫画缓存含 Nuke 自有 HTTP/内存缓存 |
| `8f82b177` | `380c35a2` | 重入元数据来源页读取已保存设置 |
| `65104165` | `f1bf64a8` | 条漫向上滑动高度变化不丢当前图像 |
| `03431b53` | `4662deef` | iOS 26 之前阅读顶栏背景 |
| `a0f466a0` | `a66ab1f4` | 听书睡眠计时器倒计时 |

`2063589d` 唯一实际 cherry-pick 冲突为上游专有、Fork 已删除的 `scripts/check_conventions_baseline.json`；保留 Fork 缺失状态，生产及测试文件正常合并。

`f15a6209` 纳入条件：固定基线全库 `git grep '^import Nuke'` 的生产引用仅漫画渲染三文件；`ImagePipeline.shared` 实例调用归属 FixedPageImageLoader，RSS 未引用 Nuke，封面使用独立 CoverImagePipeline。上游两漫画提交和本分支 Nuke 锁定同版本 12.9.0、同 revision `83e19143355b02e9261edb2323b3e1e93287ebb9`。真实缓存隔离与清理仍需 XCTest 验证。

搜索范围 UI 测试适配 `80b4c1da`、`c25c2c6e`：移除上游收费/StoreKitTestSessions 依赖、旧搜索 Tab；调用已有 `app.openSearchPage()` 从探索进入搜索，使用临时书架/书源目录，先清空选择。元数据来源 UI 的环回 HTTP 测试夹具 `ac227e10`，仅合成样本，不使用真实源。两项与第一批独立适配。

## 已运行的检查（Linux x86_64 云端）

- 14 次 cherry-pick 完成，工作区清洁；`git diff --check f03732ba..HEAD` 退出 0。
- `git diff --exit-code f03732ba..HEAD -- Yuedu-Reader.xcodeproj Resources/Yuedu-Reader.entitlements Widget ShareExtension Info.plist .github Modules/Services/iCloud Modules/Services/WebDAV Targets/Yuedu/SharedApp` 退出 0。无版本、依赖、签名、App/扩展身份、启动源或云传输变更。
- Python 正则静态对比 `Resources/*.lproj/Localizable.strings`：5 个语言各 4480 个匹配的唯一键，均恰新增 `檔案裡沒有可用的語音源`，无删除，集合一致；各语言旧有重复键额外条目 2 个未在本批改变。此检查非 plist 解析，不替代官方 Ruby/plutil 校验。
- `scripts/module_library_fixture.py` 在临时环回端口运行：`/uitest-module.json`、`/new.html`、`/s.html?k=Module` 返回期望合成数据，未知端点 404，4/4 通过。仅验证 fixture HTTP，未启动 iOS App。
- `bash scripts/sim.sh doctor` 因 Linux 无 `xcode-select` 失败；`ruby scripts/check_localizations.rb` 因 Ruby 不存在退出 127。`swift`/`xcodebuild` 均未安装，未运行任何 XCTest、Release 归档或侧载，未宣称通过。

## iOS 待验收

按实际可用 Xcode 和 iPhone 目标使用 `scripts/sim.sh` 动态解析，先跑 `ruby scripts/check_localizations.rb`，`scripts/xctest.sh` 串行定向回归：

- WebPageImporterTests、BrowserPageTextCleanupTests、TTSSourceImportTests、TTSCoordinatorTests、ThemeColorReactivityTests；
- FixedPagePrefetchDirectionTests、FixedPageWebtoonImageContinuityTests、FixedPageLongImageTests（Fork 图片解码/条漫既有行为）、CacheManagementServiceTests、CacheAutoCleanupTests、CoverImagePipelineTests；
- SearchSourceScopeSheetUITests/testConfirmStaysWhileSearchingSources；BookSourceManagementUITests；ModuleLibraryUITests/testModuleInMetadataFillSources。仅在独立测试数据环境验证，iOS 17.1+ 搜索栏可用性与 iOS 17.0 fallback 分开；前 iOS 26 阅读顶栏、动态字体和明暗主题需设备/模拟器真实视觉确认。

元数据来源 UI 前启动合成夹具：`python3 -I scripts/module_library_fixture.py`，另一个终端用 `curl --fail http://127.0.0.1:18766/uitest-module.json` 确认就绪。测试结束仅停自己启动的服务。搜索范围 UI 不依赖网络夹具；本地合成书源列表不请求远程源。

另附源码审查边界：手动 URL 导入原有 `urlInput` 在抓取中及完成后仍可编辑，保存时读取当前输入字段；这与所移植的浏览器转码 URL 固定属于不同入口，也可能造成原页内容与输入 URL 不匹配。属于既有独立缺陷，未在本批扩展修复；建议后续用请求标识与已抓取 URL 绑定，模拟 A 抓取未完成时改输入 B 的回归。无用户实际数据事件。

未推送、未合主线；正式签名/IPA 发布及真实设备验收独立。回滚为撤回本批本地提交，不涉及库格式转换。此记录的本地应用 SHA 为初次独立工作区提交；后续集成如重放提交，需保留原始上游 SHA 并以集成最终 SHA 的 CI 为验收边界。
