# Legado 基准结构与 iOS 对齐参考

**这组文档说明 Android 基准实际怎样工作，以及在 iOS 哪个边界接入；它不是“已兼容”声明，也不是照搬 Android 架构的方案。** 后续实现先查调用链和行为契约，再改代码，避免只补字段或页面。

## 固定基线

| 对象 | 本地位置 | 固定版本 |
| --- | --- | --- |
| Android | 与本仓库同级的 `../legado`，`LegadoTeam/legado` | `330e606c4d57e08adc056ff8ab7a4132c784da9a` |
| iOS | 当前 Yuedu 仓库 | `f821dc9a7f35b375ea043c07fd1b95e15465e267` |

[Android 固定代码树](https://github.com/LegadoTeam/legado/tree/330e606c4d57e08adc056ff8ab7a4132c784da9a)。文档中的 GitHub 源码链接固定到该 commit，不依赖默认分支漂移；本次依据本地代码核查，没有进行线上版本查询。

路径约定：

- `A/`：Android 的 `app/src/main/java/io/legado/app/`。
- `Y/`：本 iOS 仓库根目录。
- Android 的 `modules/`、`app/src/test/` 等路径直接从 Android 仓库根开始。

## 按问题阅读

| 要解决的问题 | 先读 |
| --- | --- |
| 项目结构、入口、数据库、缓存、阅读器和服务的职责 | [架构与状态地图](architecture.md) |
| 查看已确认产品决策和实施步骤 | [最终方案 v2.0](development-plan.md) · [分阶段执行计划](implementation-plan.md) |
| 查看当前主线、已完成能力与下一步 | [项目当前状态](STATUS.md) · [3.0.6（11）更新说明](../release-notes/legadopro-3.0.6.md) |
| 查看实际进度、测试结果与阻碍 | [验证记录](validation.md) · [项目代理指南](../../AGENTS.md) |
| 无需 iCloud entitlement 的文件夹快照同步与 TXT 位置首开校验 | [iCloud Drive 文件夹同步](../icloud-drive-folder-sync.md)（已合入 main） |
| 上游精选两批修复、RSS 兼容门槛及定向回归 | [上游精选第一批](upstream-first-2026-12-25.md) · [上游精选第二批](upstream-second-2026-12-25.md)（已合入 main） |
| 独立分支的首批正则、配置保真、文件源与规则包订阅更新 | [首批功能实施与验收](first-functional-parity-batch.md) |
| mainJs主脚本、固定输入回归、人工确认及已合入状态 | [mainJs主脚本验收](main-js-source-batch.md)（已验收并合入远端main） |
| 批量正文、章节回存与单章回退 | [批量正文验收](content-batch-source-batch.md)（自动／实站适配／人工通过，已合入main并Push） |
| 副文获取、歌词／弹幕回存及原生时间列表 | [副文独立批次](sub-content-source-batch.md)（助手自动验收通过，已合入 main 并推送） |
| 声明式与主脚本段评、详情及回复分页 | [原生只读段评](readonly-review-source-batch.md)（助手自动验收通过，已合入 main 并推送） |
| 书源和 RSS 的动态登录表单及命令 | [LoginUiV2](login-ui-v2-source-batch.md)（助手自动验收通过，已合入 main 并推送） |
| 当前基线的网页越界弹层、主动缩放、404重试与双设备复验 | [S6显示与复验](s6-web-display.md) |
| 当前基线S7的WebDAV中断恢复、后台重载与聚焦验收 | [S7中断恢复](s7-restore-interruption.md) |
| 当前基线S8的离线规模测量、真实源预审和代表请求 | [S8验收](s8-acceptance.md) |
| 自动开发门槛通过后，iframe人工验收、Release编译与设备／签名发布待办 | [S8收口与人工／发布清单](s8-release-checklist.md) |
| 回溯原方案和审查依据 | [v1.0 原文归档](development-plan-v1.0.md) · [v1.0 审查与补充建议](development-plan-review.md) |
| 书源为何导入成功却解析失败；Java/JS、登录、Cookie、变量从哪里来 | [书源与共享规则运行时](book-source.md) |
| 搜索→详情→目录→正文、纯 JS 源、批量正文、图片/音视频 | [书源与共享规则运行时](book-source.md) |
| RSS 的网页、图片、视频、注入、启动页、分类与翻页 | [RSS 与规则网页执行契约](rss-source.md) |
| 当前受限项与历史功能差距 | [项目当前状态](STATUS.md) · [历史差距复核](current-feature-parity-audit.md)（`c3eec5e1` + 当时工作区，不是当前缺失清单） |
| 借鉴另一款 iOS 阅读器哪些功能，不与 Android 基准混淆 | [全项目对比](../../Technotes/LegadoIOSFeatureComparison.md) · [吸收方案：代码索引、Swift 草案与验收顺序](legado-ios-adoption-plan.md) |
| 起点时哪些功能缺失、怎样安排阶段（历史审计） | [总体功能差异审计](../../Technotes/LegadoFeatureParityAudit.md) |
| 用户实际提供的 253 个书源、307 个 RSS 暴露了什么 | [真实源包审计](../../Technotes/LegadoRealSourceAudit.md) |

## 必须先统一的概念

1. **书源不等于文本源。** `bookSourceType` 可以是文本、音频、图片、文件或视频。
2. **Legado 订阅源不等于标准 RSS Feed。** 它还能是规则抓取站点、交互网页、图片或视频入口。
3. **有播放器不等于源可用。** 前面的源上下文、请求、解析、解密、分页和状态写回都需要正确。
4. **`java` 不是在所有地方都绑定同一对象。** URL、提取规则、源脚本、页面 JS 分别有自己的桥接对象。
5. **源级变量、请求变量、书籍/章节/文章变量、通用 cache 不是同一份状态。** 错误合并会造成丢状态或串源。
6. **数据类型数字不能混用。** `BookSourceType`、`BookType`、`SourceType`、RSS `type` 属于不同域，见架构文档。
7. **字段存在不等于被执行。** 必须追到消费点；代码注释与旧 README 也可能落后于实现。

## 后续对齐的工作方法

已完成 Q1–Q9 产品决策，形成 [最终方案 v2.0](development-plan.md) 和 [执行计划](implementation-plan.md)：首期独立本地 Fork、RSS 闭环、按 Android 源配置运行规则网页、分层代表源验收。业务术语见根目录 [CONTEXT.md](../../CONTEXT.md)，关键决策见 `docs/adr/`。整体执行确认与各阶段状态记录在执行计划；方案不等于实现完成证据。

每个任务填写下面的小型契约，不需要每次重新审计全仓库：

```text
目标行为：
Android 基准 commit：
输入：源配置 + 请求/响应 fixture + 初始状态
入口及调用链：
输出：结果、顺序、URL、媒体数据、错误
状态读写：源 / 操作 / 书籍 / 章节 / RSS 文章
副作用与权限：网络、持久化、打开网页、用户操作
缓存命中 / 网络 / 分页 / 重试或取消时的行为：
iOS 接入点：
固定输入的对照结果：
真实源/设备验收结果：
尚未覆盖的分支：
```

推荐顺序：固定响应的离线契约测试 → 应用内路由/状态测试 → 授权的真实源网络与播放验收。站点不可达、账号状态、源过期与程序不兼容分开记录。

### 针对现有样本的优先级

先补 RSS 的源会话、规则回调、`singleUrl` 打开优先级、HTML 媒体、注入与分页；再逐类型验收书源。样本中没有 `mainJs` 或 RSS type=1/2，不代表这些基准能力不需要对齐，而是需要独立 fixture，不应抢占已确认故障路径的排查顺序。

## 边界与维护

- **事实层**：文档描述固定基准的源码行为；**建议层**：iOS 接入与测试建议，不表示已实现。
- 本轮读取了构建配置、核心模型和调用链，以及部分测试源码；没有构建 Android/iOS，没有执行真实源脚本，也没有重新进行网络/播放测试。此前离线导入实验的范围单独记录在真实源包审计。
- 核心书源/RSS 路径追到了执行和状态层；备份、自动任务、TTS、Web/MCP 等在这里主要提供归属与入口，不能当作完整子系统认证。
- 保留 SwiftUI/CoreText、现有 iOS 服务与阅读位置模型；不照搬 Android 的全局单例、阻塞调用或Room主线程查询。服务器证书兼容性按用户另行确认的[ADR-0005](../adr/0005-app-wide-server-trust.md)执行，不扩大其他权限或安全例外。
- 源脚本和网页内容始终是外部输入。网络、文件、Cookie、跨 App 导航等权限需要 iOS 自身的清晰边界，不能为了兼容把页面桥接成无限制执行环境。
- 更新 Android 基准时，先核对这四篇引用的文件及契约，再更新 commit；不要只改页首版本号。
- 原始源包可能有登录/私有请求配置。文档只保留类型、数量和必要的定位编号，不复制完整脚本、请求头或凭据。
- 本地两仓库分别使用 MPL-2.0 / GPL-3.0 根许可证。对齐行为与复制源码是两件事；源码移植和公开分发前另做许可与品牌审查。
