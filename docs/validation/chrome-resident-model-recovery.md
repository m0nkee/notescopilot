# Chrome 常驻模型恢复与确定性故障回归报告（事项 32）

日期：2026-12-20 · 主机：Apple Silicon macOS `26.5.2 (Build 25F84)` · Chrome `159.0.8154.108` · TextEdit `1.20`。

## 基线与分支绑定

- 联合候选基线提交：`d3c88797b7bd2f4aae7654c0df58482040a793bd`（来源：`notescopilot-joint-2.17.0.bundle`，`refs/heads/replay/safari-chrome-resident`），树哈希核对一致：`f9554ddbaedce2576b5079a57c5d7fb6ada03f3e`。
- 修复分支：`m0nkee/fix-resident-model-recovery`（从 `d3c8879` 切出并直接提交代码、测试与报告）。
- 原工作区分支 `m0nkee/refine-input-visibility` 保持在 `5baf0663bc5f909f306fc8d11e211d750c89264b` 未改动。
- 本次不执行发布、公证或替换 `/Applications/NotesCopilot.app`。

## 根因与修复摘要

针对 `chrome-resident-independent-task_4d3a13bff4d7-supplement` 暴露的 `installed-pack-changed` 后 resident 永久失效与 Chrome 不再重新推理问题，定位并修复了以下链路缺陷：

1. **Resident 模型清单/文件 inode 与目录路径变化后无法自愈**（`src/ProofreadEngine.swift`、`src/ProofreadModelStore.swift`、`src/ProofreadModelDelivery.swift`）
   - `Pack` 新增 `directoryStamp`（以 `O_RDONLY | O_DIRECTORY | O_NOFOLLOW` 获取目录 `dev/ino/size/ctime/mtime`）并归一化目录路径，`filesAreCurrent()` 同时校验目录 inode 与清单及全部 15 个模型文件 `Stamp`。
   - `LocalProofreader.residentChromeCandidates` 在冷启动、inode/路径变更卸载（`installed-pack-changed` / `installed-pack-path-changed`）或从临界内存压力/损坏恢复后，确定性执行**纯本地**完整 15 文件校验并重载（绝不触发网络下载，保持本地优先策略），签发全新 `Pack.revision` 以杜绝旧缓存复用；损坏或校验失败时抛 `ProofreadFailure.mismatch` 拒绝请求并在 `usesDelivery` 路径同步失效 `ProofreadModelDelivery`。
   - `LocalProofreader.resolve()` 与 `candidates()` 在推理前/后同样校验 `filesAreCurrent()`，覆盖主应用与 Chrome 本地回退路径。
2. **`warning` 内存压力下 `cachedChromeRevision()` 返回 `nil` 导致丢弃有效推理结果**（`src/ProofreadEngine.swift`、`src/ProofreadChromeOwnership.swift`、`src/ChromeFieldNativeHost.swift`、`src/ChromeFieldResidentService.swift`）
   - 原 `cachedChromeRevision()` 仅在 `pressure == .normal` 返回非空，导致系统触发 `warning` 压力时，`ChromeFieldNativeHost.analyze` 与 `desktopResult` 丢弃已完成的直接排序器编辑（`reply edit=false`）。
   - 新增 `ChromePackRevision(pack:pressure:)` 并接入 `currentChromeRevision()` 与 `ChromeFieldBrowserLease.Analysis.Revision.local`，在 `warning` 压力下继续返回并区分不同压力档位的缓存键；`critical` 压力仍严格卸载双模型并拒绝共享与本地回退，恢复 `normal` 后自动重载。
   - `ChromeFieldResidentService` 串行化压力状态更新并在 `RuntimeFence` 中按压力变化轮换 `generation`，避免压力恢复与预热竞态；客户端 Unix Socket 增加有界读写超时（发送 3s、接收 11s）。
3. **模型变更/损坏期间已展示标记与撤权竞争修复**（`src/ChromeFieldNativeHost.swift`、`tools/chrome-field/extension/worker.js`、`tools/chrome-field/extension/field.js`）
   - `ChromeFieldNativeHost` 监听模型目录 `vnode` 变化（含目录替换重挂与退出清理），检测到清单或目录变更时立即清空租约缓存并下发 `model-invalidated`，`field.js` 仅清除已展示标记与 `ready` 状态（阻止过期 `Tab` 写回且不中断字段租约或新防抖请求）。
   - `ownership-yield` / `ownership-revoke` 及授权被拒时，原生宿主立即取消在途分析任务，`worker.js` 同步清除 `pending`/`queued` 与超时器，确保撤权后立即重新启用无需等待旧请求或 12 秒超时。

## 验证结果

### 1. 单元、逻辑、模型交付与真实 Core ML 回归（后台/非交互）

| 套件 / 命令 | 结果 | 说明 |
| --- | --- | --- |
| `NC_PROOFREAD_PACK=<installed> scripts/run-tests.sh proofread-tests` | **64 通过** | 新增 20 项真实 Core ML 恢复回归：冷启动、热复用、清单 inode 替换、模型文件（`ranker.json`）inode 替换、目录 `RENAME_SWAP`、路径切换、损坏拒收与原子恢复、撤权取消、`warning`/`critical`/`normal` 压力恢复、本地 `resolve()` 损坏恢复 |
| `scripts/run-tests.sh proofread-status-tests` | **54 通过** | 状态机、边界与 Chrome/Safari 归属策略 |
| `scripts/run-tests.sh proofread-inline-tests` | **356 通过** | 行内增量采样、组词保护与选区策略 |
| `scripts/run-tests.sh selai-tests` | **129 通过** | 选区权限、隐私名单与范围迁移 |
| `scripts/run-tests.sh writeback-tests` | **205 通过** | 写回校验与撤销策略 |
| `scripts/run-tests.sh update-tests` | **78 通过** | 应用更新元数据与防降级校验 |
| `scripts/check-model-delivery.sh` | **13 通过** | 离线导入、本地优先零字节复用、断点续传、损坏按缺文件修复、风险路径与磁盘空间检查 |

### 2. 真实 Chrome + 真实 Core ML 生命周期与恢复回归（后台/离屏隔离）

执行入口：`tests/chrome-field/resident-recovery.mjs`（使用 Apple Development 同签名 `ChromeFieldFixture.app`、真实 Chrome `159.0.8154.108`、真实 Core ML 副本、隔离 profile / 私有 Home / 仅回环网络与 AF_UNIX 套接字）。**以下为后台离屏 Chrome 计时，与真实前台输入计时分开记录，不计为真实前台宿主通过。**

| 轮次 | 用例 | 结果 | 关键观察（后台/离屏） |
| --- | --- | --- | --- |
| `round1-cold-warm` | 冷启动 resident 首次请求 | **PASS** | `coldMarkerMs=2454.6 ms`，resident 完整校验 15 文件并预测 1 次，Chrome 宿主 0 次装载、0 次本地预测 |
| `round1-cold-warm` | 热复用同句缓存与 3 句新输入 | **PASS** | 同句命中 `analysis-cache-hit resident=true`（0 附加预测）；3 句后台标记耗时 `241.3 / 251.5 / 348.8 ms`，Chrome 宿主 0 装载 |
| `round1-cold-warm` | Y 桌面校对复用 + 写回撤销 | **PASS** | `yPreviewMs=332.4 ms`，Y 宿主 0 装载、0 本地预测，写回核验后原生 Undo 恢复原文 |
| `round2-model-replace-corrupt` | 清单 `manifest.json` inode 替换 | **PASS** | 立即清除旧标记，resident 记录 `installed-pack-changed` 并重验 15 文件重载 1 次，Chrome 宿主 0 本地装载，后续同句命中新缓存 |
| `round2-model-replace-corrupt` | 模型文件 `ranker.json` inode 替换 | **PASS** | resident 重验 15 文件并重载，返回 `edit=true`（`1290.3 ms`） |
| `round2-model-replace-corrupt` | 模型目录 inode 替换 | **PASS** | resident 检出目录 inode 变化并重载，返回 `edit=true`（`2046.6 ms`） |
| `round2-model-replace-corrupt` | 清单损坏阻断旧 Tab 写回 + 恢复 | **PASS** | 旧标记在 250 ms 内清除，原生 `Tab` 不改写 DOM，损坏期间 `edit=false` 且 0 预测，原子恢复后重载并 `edit=true` |
| `round2-model-replace-corrupt` | 内容摘要篡改 / 截断清单 / 损坏 `ranker.json` | **PASS** | 3 项损坏均安全拒收（0 预测），原子恢复后逐一重载成功 |
| `round3-revoke-pressure-timeout-restart` | 在途扣留期间字段撤权与立即重开 | **PASS** | 撤权取消在途任务并清标记，立即重开 `reenableMs=255.3 ms` |
| `round3-revoke-pressure-timeout-restart` | `warning`/`critical` 压力与自动恢复 | **PASS** | `warning` 保持直接模式输出；`critical` 卸载双模型并拒绝（0 回退）；恢复 `normal` 后无需 `rewarm` 自动重载恢复 |
| `round3-revoke-pressure-timeout-restart` | 12 秒 worker 超时与同端口恢复 | **PASS** | 14.3 秒人工扣帧触发 12 秒超时取消，0 迟到标记/写回，同端口下一次请求恢复 `edit=true` |
| `round3-revoke-pressure-timeout-restart` | resident 退出回退与重启恢复共享 | **PASS** | resident 退出后 Chrome 宿主本地回退预测 1 次；新冷启 resident 重建同套接字后，同 Chrome 宿主无缝切回共享推理并命中热缓存 |

### 3. 真实前台宿主输入到标红 P95 测量（独立计账）

测量目标：真实 macOS **TextEdit `1.20`**（`com.apple.TextEdit`），通过真实 `CGEvent` Unicode 键盘输入驱动生产 `LiveProofreadController` + `LocalProofreader` + `ProofreadHost` + `ProofreadUnderlineView.draw(_:)`，在解锁桌面下对新建临时 `.txt` 文稿执行 1 次冷启动 + 20 次热态真实输入（测量期间切至 `com.apple.keylayout.ABC` 以匹配 TextEdit 无 `AXMarkedTextRange` 的输入法策略，结束后自动恢复原 `com.apple.inputmethod.SCIM.ITABC` 并关闭临时文稿）。

- **真实输入到标红绘制计时（`underline-draw - inputDone`，真实前台主指标）**：
  - 冷启动（n = 1）：**`1524.9 ms`**
  - 热态（n = 20，20/20 出现真实红线绘制）：Min **`228.2 ms`** · P50 **`290.2 ms`** · **P95（19/20 最近秩）`347.2 ms`** · Max **`1382.6 ms`**（Trial 14 偶发长尾）
- **后台管线分段计时（严格与真实输入总耗时分开记录）**：
  - 文本稳定提交（`input-commit - inputDone`，热态 n = 20）：P50 **`230.5 ms`** · P95 **`247.9 ms`**
  - Core ML 推理（`model-predict finished - started`，热态 n = 20）：P50 **`20.7 ms`** · P95 **`26.5 ms`**（Max `294.3 ms`，冷启动 `240.7 ms`）
  - 布局与红线绘制（`underline-draw - predictFinish`，热态 n = 20）：P50 **`14.8 ms`** · P95 **`47.2 ms`**

原始证据与逐次数据保存于本工作区忽略目录 `build/resident-recovery-20261220/evidence/`。

## 无模型安装包与本地优先审计

- 隔离构建：`NC_BUILD_OUTPUT=build/resident-recovery-20261220/artifacts/NotesCopilot-Slim.app NC_CODESIGN_IDENTITY="Apple Development: leimonkee@gmail.com (8JFK9W6P92)" ./build.sh`
- 无模型检查：`python3 scripts/check-model-free-app.py` 返回 **`MODEL-FREE APP OK: 12383275 bytes`**（不含任何 `.mlmodelc`、词表或旧内嵌模型元数据，仅保留固定 SHA-256 的 `proofread-model-index.json`）。
- 签名与配置：`codesign --verify --deep --strict` 通过，`plutil -lint` 通过。
- 本地优先策略：resident 路径只校验并装载已安装目录中的本地模型，绝不触发网络下载；`check-model-delivery.sh` 13/13 确认本地复用零网络字节。

## 清理核对

- 3 轮 Chrome 回归结束时均关闭测试页、退出 Chrome、终止 resident 与原生宿主进程、移除临时 profile 与 `/private/tmp/nc-resrec.*` 套接字目录，3 轮 `cleanup.stillAlive` 均为 `[]`。
- TextEdit 真实前台测量结束后自动清空并关闭临时文稿、删除临时文件与隔离偏好域、恢复原输入法 `com.apple.inputmethod.SCIM.ITABC`，事后复检 TextEdit 窗口数为 `0`，无残留测试进程。

## 明确剩余阻断（不可直接发布）

1. **发布签名与公证缺失**：当前环境仅有 `Apple Development: leimonkee@gmail.com (8JFK9W6P92)`，缺少 `Developer ID Application` 证书与 Apple 公证票据（Gatekeeper / stapler 仍未通过）。
2. **正式 Chrome Web Store 扩展身份未配置**：源树尚未配置经公开商店核实的 `NCChromeWebStoreExtensionID` 与正式商店来源 ZIP；本次 Chrome 回归使用的是隔离加载的开发版扩展，不能替代商店正式扩展的前台验收。
3. **非本项范围的其他联合未闭环项**：
   - 真实 Safari 前台扩展加载、授权以及姐妹审计记录的旧心跳/错窗/单来源撤权反例仍待 Safari 专项关闭。
   - 真实 Notes 前台冷启动及 `notes-cold-joint-20261220` 记录的空 `AXDocument` + 中文 IME + per-call AX latency 边界失败仍待专项关闭。
   - TextEdit 在中文输入法（`SCIM.ITABC`）下因宿主不暴露 `AXMarkedTextRange`（`-25205`）按既定安全策略暂停，本次 TextEdit 前台 P95 测量在 `ABC` 布局下完成，中文 IME 真实组词前后台边界仍受宿主 AX 能力约束。
