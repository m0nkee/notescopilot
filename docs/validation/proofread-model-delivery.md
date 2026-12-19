# 独立校对模型交付验证

2026 年 12 月 19 日，Apple Silicon Mac，Swift 6.3.3。工作树 `m0nkee/refine-model-delivery` 从 v2.16.3 公开提交 `02c0799184cd197e3eeac56a72b92b407299c258` 开始。GitHub 发布元数据和下载的签名 DMG 一致。Orca 初始化报告曾提示 setup 失败，派工处于 `ready`。当前工作区未接收到具体钩子错误或日志。隔离基线构建和后续独立构建、Core ML 推断及签名更新夹具均可运行，未使用已安装实例执行测试。

## 可复用制品

本工作树的 `build/model-delivery/official-artifacts/` 保留由正式签名 v2.16.3 DMG 重建的制品。构建脚本在第二份已安装资源上也生成了相同的归档与索引。`scripts/release-proofread-model.py verify` 和 `shasum -a 256 -c` 均通过。

| 制品 | SHA-256 | 大小 |
| --- | --- | ---: |
| 正式 v2.16.3 DMG | `e24387548b6614dc5d85f9801a4fb1eac8d6daddbbdf30e153c5552d3896802a` | 392,020,792 B |
| 精简验证 DMG（本地 ad hoc 签名） | `e2de3d397ab8594c86994c19adb226c9b23bcfac7bbe1c94c388207a7045fee6` | 3,984,309 B |
| `NotesCopilot-ProofreadModel-macbert-csc-domain-context-v3.tar` | `152512678b0e28847480f3a4e0ee34cca06459565b13567b996a0117dea0dbf6` | 436,346,880 B |
| 同名 `.tar.manifest.json` | `f0793330ac5baf2303c357c1da5e0152ec9fbb04b2f2f834d3345f1bc5bfcd94` | 4,378 B |
| 旧版 `ProofreadModel/manifest.json` | `9553b3cea5096e02793fa32dbfe1df8bfba39f67dba504685a2f280c01ce91ec` | 1,652 B |

独立归档中的四个许可证和来源文件随模型发布。签名应用中的固定索引 SHA-256 确定可信版本、路径、范围和文件摘要。应用 DMG 继续使用 `NotesCopilot-<版本>-arm64.dmg` 与同名 SHA-256 文件。发布模型时使用独立 `proofread-model-v1` prerelease；先验证该地址提供正确的字节范围，再发布正式应用资产。详细步骤见[模型发布顺序](../LOCAL-PROOFREADING.md#build-and-publish-the-independent-model)。

## 本机执行

日志位于 `build/model-delivery/evidence/`，精简验证 DMG 位于同目录的 `final-slim/`。以下验证使用隔离目录。

| 命令 | 观察结果 |
| --- | --- |
| `scripts/check-model-delivery.sh` | 11 项通过。合成归档覆盖完整性、范围校验、断网、去重、断点续传、损坏修复、风险路径和磁盘容量判断。 |
| `scripts/check-model-delivery.sh "$model" "$archive" "$legacy_dmg"` | 真实 v2.16.3 资源通过。新装下载在中途断开，随后两个并发请求合并完成安装，共 15 个范围请求、436,146,201 个模型字节，为去重后的准确总量。破坏唯一一份 `ranker.json` 只重传该文件的 89,645 字节；如果相同摘要仍在本机，修复零传输。两次独立进程重启均传输零模型字节。离线归档导入、旧应用、单独挂载的旧 DMG 及已挂载镜像复用均通过。 |
| `scripts/check-model-upgrade.sh "$model"` | 两套旧版本发布提交的更新器源码相同，两个版本的 Apple 签名后台夹具均完成升级。分别用 0.541 秒与 0.577 秒在启动确认前保留原模型，旧更新器随后删除其交易目录。人为设定不安全存储后，v2.16.3 更新器回退，原签名应用和模型仍在。 |
| `NC_PROOFREAD_PACK="$model" scripts/run-tests.sh proofread-tests proofread-inline-tests update-tests` | 29 项校对与 Core ML 检查、324/324 项行内检查及 78/78 项更新检查通过。更新测试在模型资产排第一时仍获得预期的应用 DMG 和校验文件。 |
| `scripts/run-tests.sh selai-tests writeback-tests` | 120 项选区和实时校对许可检查、177 项写回检查通过。 |
| `curl --range 1024-2047` 对公开 v2.16.3 DMG 发出 GET | 公开 GitHub CDN 返回 HTTP 206，1,024 字节与本地已验真 DMG 对应偏移完全一致。公开 `/releases/latest` 返回 v2.16.3。运行时模型测试通过本地可计量 HTTP 服务。 |
| `NC_CODESIGN_IDENTITY=- ./build.sh`、`scripts/package-dmg.sh`、只读挂载后二次审计 | 应用和挂载后应用均通过去模型审计及代码签名验证。应用文件总量 10,815,249 字节，DMG 较 v2.16.3 减少 98.98%。正式旧包因内嵌模型元数据被审计脚本拒绝。 |

## 集成接口

- `ProofreadModelDelivery.shared.phase` 是主 actor 上的可观察资源状态，区分未检查、检查、本机缺失、导入、字节进度、验证、可用与明确失败。`.available` 只表示资源可用。`ProofreadModelFailure` 对下载、磁盘与校验问题提供本地化错误。
- `LocalProofreader.shared` 通过新增解析层取得模型目录。保留 `await warm()`、`await candidates(_:)` 以及测试的显式路径与摘要入口。模型解析和推断失败均抛错，调用方完成实际推断后再记录已查。质量组的模型推断与排序可继续从现有 `load`、`candidates` 中接入。
- `ProofreadPreferences.isEffective` 与现有宿主许可判断一致。自动准备还要求辅助功能权限。显式本地校对为另一条按需入口。启动只探测本机，设置使用同一 `phase` 展示详情及重试。
- `UpdateInstaller.handleHelperInvocation(preservePreviousModel:)` 默认保持无回调的入口可用。应用入口传入保存函数。在兼容的旧更新器回执前同步校验并持久化已原子交换到 `Replacement.app` 的旧资源，失败则沿用既有回退。发布时保留这条握手以及 `main.swift` 启动后的后台 `probe()` 调用。提交沿用当前 `Info.plist` 版本，正式版本号由统一发布环节递增。
- 与其他组整合时，`LiveProofread.swift` 的预热路径、`ProofreadSettings.swift` 的模型状态区和 `ProofreadEngine.swift` 的资源解析与模型调用入口可能有相邻修改。合并后保留状态组和宿主组各自的事件与配置，同时保留本地 `phase`、缺失错误传播和取消行为。

## 覆盖边界

签名旧更新器验证使用公开同版本源码和真实模型的隔离后台夹具。前台 Finder 拖入、辅助功能界面和生产签名由统一验收执行。旧版应用被 Finder 覆盖且唯一模型副本消失时，离线恢复需要旧 DMG、保存的旧应用或独立归档。真实磁盘容量不足通过 `statfs` 的必然超容量输入验证，未填满主机磁盘。新模型地址的生产 CDN 请求待独立制品公开后验收。CI 工作流已提交，远端运行属于统一集成环节。
