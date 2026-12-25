# iCloud Drive 文件夹同步（独立侧载验收分支）

基线：Fork `f03732baa3274abe318e0ffc01640e7b9e496d4b`。原 CloudKit 停用（ADR-0006）、WebDAV、Bundle ID、App Group 和签名配置不变。本功能使用系统 Files 授予的用户选择目录，iOS bookmark 仅保存在本机，读写期间开启/结束 security scope 并使用 NSFileCoordinator。无需新增 iCloud/CloudKit entitlement；App 本身仍需合法侧载签名。

## 首阶段可用范围

在 **设置 → 备份与同步 → iCloud Drive 文件夹同步** 选择一个专用 iCloud Drive 目录（也可选择本机目录）。选定本地普通 TXT/reflowable EPUB 书籍后，手动导出完整快照。另一设备选择同一目录，刷新，选择需要的快照恢复。默认保留不同的本机进度；明确选择快照进度才覆盖原文相同且兼容的一本书的进度。书的 UUID 保留，缺少的书加入现有书架，本机无关数据不会删除或整体覆盖。

- 本地可读的快照内容是规范化 JSON 清单与原始书籍，不包括书源、RSS、登录配置、cookie、远端 URL、阅读历史、书签、分组、封面或其他设置。没有额外加密；iCloud Drive 是 Apple 管理的文件服务，若要求仅自己掌握解密密钥，需要另行实现端到端用户密钥加密。勿选择共享文件夹存放私人书籍。
- 每次最多 128 本、单本 512 MiB、合计 2 GiB，以 1 MiB 块流式复制。暂不支持固定版式、转换格式、在线/远端缓存等。书架百分比可能在打开书后才更新，精确阅读位置以独立位置文件为准。原始位置未保存原文 SHA；若曾用 Files 外部修改正文，旧位置不一定仍对应该处文字，需实际回读确认。
- 手动同步；系统异步上传/下载，写入本地文件提供者不等于已经上传。未实现后台实时同步、自动双向冲突合并、跨设备自动删除或历史自动回收。本阶段每次创建独立快照，重复备份会占用空间，用户可在 Files 自主管理，勿删除还在传输中的目录。
- 目录结构为 `LegadoPro-FolderSync-v1/format.json` 及 `<snapshot UUID>/manifest.json`、`<book UUID>.txt|epub`。清单后写，但接收端仍逐个核对长度及 SHA-256，所有资产通过校验后才开始本机恢复。生成的文件名不从远端文本/标题拼接；同名同长度但字节不同仍是冲突。本机导入文件名由本机生成；相同内容但不同书籍 UUID 独立。
- 缺少清单、格式不兼容、读取错误或下载未就绪不会当成空目录；新格式阻止写入旧命名空间。可显式选择已发现并验证的旧快照恢复。单本恢复回执区分新增、本机一致、内容冲突、位置冲突、版本不兼容、写入失败。书架真实落盘后再核验。
- 取消授权只清除本机 bookmark；掉签/卸载、换签名或 Bundle ID 之后可能需重新选择同一目录。未上传的数据不会因为重新选择而自动找回。

## 验收门槛

1. 自动：FolderSyncTransportTests、FolderSyncLibraryAdapterTests、ReadingPositionSyncTests、AuthAndICloudConfigurationTests、WebDAVVersionedBackupTests、五语本地化；同名等长 ALPHA→BRAVO、缺资产、摘要不符、新版本独立信封、未完成快照、重复恢复保留无关书、进度默认保留/显式替换/不兼容与损坏、staging 被篡改。
2. 未签名 IPA：仅验证 Xcode Release 编译与打包，不证明真实签名和设备。使用既有全能签流程签测试包，不提供证书或账号数据。保留正式 App 数据，不卸载真实书架；优先独立测试身份/备用设备。
3. 真机：侧载启动；文件夹选择、退出页面/重启 App 后可刷新；取消选择/取消授权不写；离线/权限被撤回报错且不清空本地；iOS 17 的设置 sheet 内系统选择器、iPad 多场景须单验。
4. 两设备：用合成 TXT（明确段落 marker）及合成普通 EPUB，A 书中某段记录进度并手动导出；B 选同一目录，等待系统传输，恢复后实际开书核对 UUID 对应段落，B 另一本书保留。B 更新位置并导出，A 选择默认保留及显式使用快照两条路径。对照同 UUID/不同正文不得写进度。同签重签/重新授权后再验；签名不同不代表 Widget/Share App Group 可用，两者以签名实机测试为准。

## 分支发布边界

`.github/workflows/folder-sync-validation.yml` 仅在此独立分支触发，先完成模拟器回归，再输出未签名 IPA。原手动发布工作流不变。Linux 开发环境无 Xcode，不能宣称 iOS 测试通过；CI 绿和上述真机条件通过后才允许合入主线。真机未验证前保留独立分支；回滚只需不使用/撤销测试分支的目录绑定，外部文件由用户决定保留。

开发环境初检（2026-12-25）：Linux Dot Cloud，`git diff --check` 和五语新增 47 键集合校对通过；`test_package_unsigned_ipa.py` 14 项通过，`test_fork_configuration.py` 6 项通过，另外 3 项因无 macOS `plutil` 未能运行；Xcode/Swift 与 Ruby 不可用。以上不代替分支 macOS CI。签名、原 CloudKit、原 WebDAV、原手动构建和项目配置 8 个基准文件已逐字节对照未变。
