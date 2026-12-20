# 宿主兼容与联合发布前验收报告（v2.17.0 · 事项 42）

日期：2026-12-20  
工作区：`refine-integration-release`  
集成新分支：`m0nkee/release-host-compat-2.17.0`  
宿主环境：macOS 26.5.2 (arm64)、Google Chrome `159.0.8154.108`、Apple Notes `4.13`、Safari（系统内置）、Orca

## 1. 分支整合与提交链

以联合候选 `d3c8879` 为基线创建新分支 `m0nkee/release-host-compat-2.17.0`，整合全部 3 项已完工输入并补充第 4 项宿主兼容修复：

1. 基线输入：`d3c8879`（Chrome resident proofreading + 浏览器停服围栏）
2. 合并 `133ad29`（`m0nkee/fix-resident-model-recovery`：resident 模型/运行故障确定性恢复）
3. 合并 `4565e09`（`m0nkee/fix-writeback-staleness-ime`：异步写回过期复验与中文 IME 保护）
4. 合并 `f3c5c1e`（`m0nkee/fix-notes-document-identity`：Notes 公开文档身份与冷启动硬化；冲突仅 1 处 `src/ProofreadEngine.swift` 的 `resolve(localOnly:isCurrent:)` 合并保留双方逻辑，合并提交 `5ebce2a`）
5. 宿主兼容修复提交 `c751ed0`：修复 Safari 过期心跳重新接管、同网址同字段错窗归属、单来源/端口/权限撤权、焦点切换后迟到 hold 立即 yield、写作面板打开期间心跳保活，以及 `ProofreadSafariOwnership` 的 Swift 6 actor 隔离警告。

## 2. Safari 专项修复与回归

| 问题项 | 修复要点 | 回归证据（离屏 / 后台） |
| --- | --- | --- |
| 过期心跳重新接管 | `src/SafariFieldBridge.swift` 在 `.hold`、`.desktop`、`.check`/`.poll` 检测到已过期 `binding`（`lease.activeID() == nil`）时立即 `retire(target)` 并拒绝续租（`granted=false`）；`tools/chrome-field/extension/field.js` 在 Safari 租约到期或被拒后结束旧心跳，需新交互生成全新 UUID | `tests/safari-field/WebKitFixture.swift --wire` **30/30 PASS**：覆盖到期后直接旧心跳拒收、后继租约 yield 后旧心跳仍拒收且桌面不被阻塞、新租约可接管且无法轮询旧分析 |
| 同网址同字段错窗归属 | `src/SafariFieldWire.swift` 增加 `WindowFrame`；`tools/safari-field/extension/worker.js` 从 `browser.windows.get` 采集真实窗口坐标并在切换标签/窗口后立即 yield 迟到 hold；`src/ProofreadSafariOwnership.swift` 强制核对非空 `windowFrame`、与当前 `AXWindow` 匹配（4pt 容差）且遍历 Safari `kAXWindowsAttribute` 排除重叠/歧义窗口，不满足即 fail-closed 退回 `.safariFieldHandoff`；`SafariFieldBridge` 在 `lease.renew` 后二次复核 `currentHost.same(as: attributedHost)` | `WebKitFixture.swift --wire` 新增 4 项负对照全部通过：无窗口证明描述符拒收、错窗坐标拒收、重叠歧义双窗 fail-closed、单窗唯一匹配精确绑定 `.safariFieldAdapter`；消除 `ProofreadSafariOwnership` Swift 6 警告 |
| 单来源撤权误伤其他窗口 | `tools/safari-field/extension/worker.js` 将 `permissions.onRemoved` 升级为 `shouldRevokePage` + `patternMatchesOrigin`（支持 scheme/host/wildcard/port/path 精确匹配，同时识别 `activeTab`/`scripting`/`nativeMessaging` 必需权限撤销，忽略无关可选权限）；`action.onClicked` 同步失活其他窗口/标签焦点状态 | `tests/safari-field/worker-test.mjs` **15/15 PASS**；原 `bff4e41` 失败夹具 `windows.mjs` 复跑 **4/4 PASS**（原为 3/4） |
| 扩展加载、写作与权限打包回归 | 保持写作面板持有 OS 焦点时（`win.focused === false`）Safari 心跳不被误取消；验证带 Apple Development 签名与专用 App Group（`87VJ66K89K.ncshostcompat`）的包含应用与内嵌 `.appex` 构建 | WKWebView 实模校对 **8/8 PASS**、固定回包 **8/8 PASS**、WKWebView 写作 **11/11 PASS**、WKWebView 写作 `--legacy` **11/11 PASS**；`tools/safari-field/build-macos.sh` 构建成功、`codesign --verify --deep --strict` 通过、`MODEL-FREE APP OK: 12882666 bytes` |

> **诚实边界说明**：真实 Safari 前台加载扩展、站点授权与双窗实机 AX 焦点换手本轮**未执行**（当前环境缺少可回滚专用 Safari 账号与 Developer ID/公证签名，且按约束不得注册/改动本机 Safari 扩展状态或 `/Applications/NotesCopilot.app`）。上述 Safari 证据严格归类为**离屏/后台与静态签名构建**，不替代真实 Safari 前台验收。

## 3. 分层实测结果（严格区分真实前台 / Headless / 离屏）

原始证据目录（仓库忽略路径）：`build/host-compat-release-20261220/`。

### 3.1 真实前台宿主（Real Foreground）

| 宿主与样本 | 实测指标与结果 | 证据文件 / 边界 |
| --- | --- | --- |
| **Chrome `159.0.8154.108` 真实前台**（可见正常窗口，`hasFocus=true`、`visibility=visible`、`CGWindowListCopyWindowInfo` 在屏窗口与 `NSWorkspace.frontmostApplication` 双重核实） | - **冷启动输入到标红绘制（n = 1）**：**`1752.4 ms`**<br>- **热态输入到标红绘制（n = 20 独立错词句，含 180 ms 稳定防抖 + IPC + 推理 + `requestAnimationFrame` 绘制）**：Min **`241.9 ms`** · P50 **`251.6 ms`** · **P95（19/20）`273.7 ms`** · Max **`275.8 ms`**<br>- **独立计账的后台 resident Core ML 推理（n = 27）**：Min **`41.9 ms`** · P50 **`47.83 ms`** · P95 **`190.33 ms`**（含冷启首帧 `275.21 ms`，热态 41.9–66.0 ms）；Native Host 本地装载 **`0`** 次、本地预测 **`0`** 次<br>- **12 秒实时校对超时期间（实测 `timeoutElapsedMs = 12417.55 ms`）**：<br>  1. 独立连接普通写作（`⌃⇧U` → 润色 → `R` 替换 → 1 步 `⌘Z` 撤销）完整通过；<br>  2. 框内普通输入（`0.31 ms` 无阻塞、0 过期标红）与 1 步 `⌘Z` 撤销通过；<br>  3. 12 秒超时取消后 0 迟到标红/写回，同端口下一次校对立即恢复（`recoveredMarker = true`）<br>- **同前台交互**：光标 `⌃⇧I` 插入 + 1 步 `⌘Z`、主动悬停 `Tab` + 1 步 `⌘Z`、选区 `⌃⇧I` 追加 + 1 步 `⌘Z`、选区 `⌃⇧R` 替换 + 1 步 `⌘Z`、中文 IME `compositionstart` 立即清标红并阻断 `⌃⇧I` 全部通过 | `build/host-compat-release-20261220/chrome-foreground/report.json`<br>**阻断保留**：使用隔离加载的开发版扩展（`unpacked-development-fixture`），**正式 Chrome Web Store 扩展 ID 仍缺失**，不可视为商店正式扩展前台通过 |
| **Apple Notes `4.13` 真实前台**（来自合并输入 `f3c5c1e`） | 见 [notes-document-identity-2.17.0.md](notes-document-identity-2.17.0.md)：空 `AXDocument` 下主窗（`source=main-selection`）与独立窗（`source=single-window`）均绑定成功、边缘/菜单入口标红、中文 IME（`SCIM.ITABC`）组词 0 读取暂停、换稿清标红、迟到结果拒收、失焦 0 读取、原生 Tab + 1 步撤销精确还原文本与 RTF SHA-256；保留原报告已披露的真实前台边界缺口（冷启动 `notesModelRetry` 未单独复现、悬浮卡 AX 未抓全、435 笔记目录间歇 `editorTimedOut`） | `f3c5c1e` 原始前台证据 + 本集成树 `notes-editor-tests` 108/108 回归验证 |
| **Safari / Orca 真实前台** | **未执行**（Safari 缺可还原测试环境与 Developer ID/公证；Orca 未操作当前运行中的交互会话窗口以避免污染） | 不以离屏/headless 结果替代 |

### 3.2 Headless / 隔离后台浏览器

| 套件 | 结果 | 关键覆盖 |
| --- | --- | --- |
| `tests/chrome-field/resident-recovery.mjs`（3 轮全量） | **12/12 PASS** | 冷热复用（0 本地装载）、Y 写回+撤销、`manifest.json`/`ranker.json`/目录 inode 替换确定性重载、3 类损坏 fail-closed + 原子恢复、在途撤权重开、warning/critical/normal 压力自动恢复、12s 超时同端口恢复、resident 退出回退与重启恢复共享 |
| `scripts/check-chrome-field-release.sh`（真实 Chrome `159.0.8154.108` 无头隔离） | **12/12 PASS** | 无商店 ID（`noRelease`）、非开发模式忽略 `--load-extension`、自愿连接边界、外部/符号链接冲突保护、manifest inode 保留与外部改写不覆盖、移位/升级修复、扩展 ZIP 可复现校验 |

### 3.3 离屏 / 自动化套件（全量在集成新分支复跑）

| 套件 | 结果 |
| --- | --- |
| `scripts/run-tests.sh`（全部 14 个 Swift/Python 套件：`proofread-status-tests` 54/54、`proofread-inline-tests` 365/365、`proofread-tests`、`selai-tests`、`slashgroup-tests` 103/103、`template-tests`、`urltitle-tests`、`writeback-tests` 214/214、`in-place-writeback`、`template-runner-tests` 39/39、`chat-tests`、`library-tests`、`product-tests`、`update-tests`） | **全部 PASS** |
| `scripts/run-tests.sh writeback-host-fixtures`（AppKit + WKWebView detached & hidden-window） | **全部 PASS** |
| `tests/notes-editor-tests/run.py revised`（含真 Core ML、`NO-REF timed-menu/edge`、冷启动、公开文档身份） | **108/108 PASS** |
| `scripts/check-model-delivery.sh`（独立模型分发、零网络字节复用、断点续传与损坏修复） | **13/13 PASS** |
| `tests/safari-field/run-webkit.sh`（native wire + WKWebView 真模型 + 固定回包） | **30/30 + 8/8 + 8/8 PASS** |
| `tests/safari-field/run-writing.mjs`（标准 + `--legacy`） | **11/11 + 11/11 PASS** |
| `tests/safari-field/worker-test.mjs` + `bff4e41/windows.mjs` + `tests/chrome-field/field-ime-staleness.test.mjs` | **15/15 + 4/4 + 3/3 PASS** |

## 4. Notes / Safari / Chrome / Orca 跨宿主行为一致性核对

| 宿主 | 一键插入（Insert） | 追加（Append） | 替换（Replace） | Tab | 1 步原生撤销（Undo） | 中文输入法保护（IME） | 本轮验证层次 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **Notes** | 光标处 `⌃⇧⌘I` / 面板 `I` 经 `NotesBridge.writeInstruction` 原子粘贴写回 | 选区态遵循统一 `needsSelectionEnd` 安全策略（提示先置光标至选区末再 `⌃⇧⌘I`，避免无确认破坏富文本） | 选区 `⌃⇧⌘R` / 面板 `R` 原子替换并保留周边样式；行内校对不自动改写 Notes 正文 | 桌面 AX 显式不拦截（`!host.isNotesObservation` 且 `supportsTab=false`），保持原生 Tab | 单次原子写入支持 1 步 `⌘Z` 还原精确文本与 RTF | `AXMarkedTextRange` + `AXTextInputMarkedRange` + `SCIM`/`TCIM` 候选窗双检，组词态 0 正文读取并阻断写回 | 离屏/自动化（集成树 108/108 + 214/214）+ `f3c5c1e` 真实前台 |
| **Safari** | 光标处 `⌃⇧I` 插校对稿；写作面板（`⌃⇧U`）光标处 `I` 单步 `insertText`（含多行） | 选区 `⌃⇧I` 或写作面板 `I`/`A` 直接追加在原选区末尾 | 选区 `⌃⇧R` 或写作面板 `R` 精确替换 | 仅在主动悬停 + 标红可见 + 非组词时单次 `Tab` 接受错词（防连发与同回合竞态）；其余保持原生导航 | 单次可信 `insertText` + 1 步原生 `historyUndo` 精确还原文本与选区 | `field.js` 组词/取消/上屏/切输入法保护 + `ChromeFieldDesktopSession` 双检 `hasMarkedText` 与候选窗 | 离屏 WKWebView + Native Wire + Worker 全通过（真实 Safari 前台未测） |
| **Chrome** | 光标处 `⌃⇧I` 插校对稿；写作面板（`⌃⇧U`）光标处 `I` 单步原生插入 | 选区 `⌃⇧I` 或写作面板 `I`/`A` 直接追加在原选区末尾 | 选区 `⌃⇧R` 或写作面板 `R` 精确替换（含 12s 校对超时期间） | 与 Safari 共用 `field.js`：主动悬停标红接受单次错词；未悬停/超时/组词/撤权保持原生导航 | 真实前台 Chrome `⌘Z` 1 步精确还原（覆盖 Insert/Append/Replace/Tab/超时写入） | 与 Safari 共用 `field.js` + 桌面侧双检候选窗，真实前台 `compositionstart` 立即清标红并阻断写回 | **真实前台 Chrome 159（开发扩展）** + Headless 24/24 + 自动化 |
| **Orca** | 经统一 `InstructionInsertionTarget` + `InputFieldBridge.writeInstruction`（`⌃⇧⌘I` / 面板 `I`）原生 Edit→Paste 原子写回并复验（兼容 NBSP 边界） | 选区态与 Notes 一致遵循 `needsSelectionEnd` 安全策略，不盲改选区 | 选区 `⌃⇧⌘R` / 面板 `R` 核验窗口/WebArea/文档/焦点/选区后原子替换；`ExplainContext` 仅允许 `ProseMirror` 可编辑区取邻近上下文 | 桌面 AX 显式不拦截（`supportsTab=false`），保持 Orca 原生 Tab | 单次原生 Paste 菜单派发支持 1 步 `⌘Z` 撤销 | 经统一 `AXText.hasCommittedWritingInput`（双 marked-text 属性 + `SCIM`/`TCIM` 候选窗）保护 | 自动化 / 离屏（`writeback-tests` 214/214、`selai-tests`、`writeback-host-fixtures`；真实前台未操作当前会话） |

> **一致性结论**：4 个宿主在单步可撤销、过期/换焦/换文稿拒收、中文 IME 组词与候选窗保护、以及桌面 AX 不误拦 `Tab` 上完全一致；差异仅在于架构设计的预期分层——扩展托管的浏览器纯文本字段（Safari/Chrome）支持选区态直接追加和悬停 `Tab` 接纳，而桌面 AX 宿主（Notes/Orca）保持 `needsSelectionEnd` 安全引导与原生 `Tab`。

## 5. 发布就绪矩阵（Release Readiness Matrix）

| 核对项 | 状态 | 实测证据与输出 |
| --- | --- | --- |
| **应用无模型打包** | **PASS** | 主候选 `NotesCopilot.app`：`MODEL-FREE APP OK: 12537410 bytes`；Safari 含扩展包：`MODEL-FREE APP OK: 12882666 bytes`。包内仅含固定清单 `proofread-model-index.json`（SHA-256 `9553b3ce...`），无 `.mlmodelc`/权重/词表；`NCChromeFieldDevelopmentBuild` 不存在 |
| **开发签名完整性** | **PASS（仅开发链）** | 主 App、Safari App + `.appex`、DMG 均以 `Apple Development: leimonkee@gmail.com (8JFK9W6P92)`（Team `87VJ66K89K`）签名，`codesign --verify --deep --strict` 全部 `valid on disk` / `satisfies its Designated Requirement` |
| **Developer ID / Gatekeeper / 公证** | **BLOCKED（外部凭据缺失）** | 本机可用证书仅 1 张 `Apple Development`，无 `Developer ID Application` 证书与公证凭据。<br>- `spctl -a -vv NotesCopilot.app`：**exit 3**（`rejected`, `origin=Apple Development`）<br>- `spctl -a -t open ... NotesCopilot-2.17.0-arm64.dmg`：**exit 3**（`rejected`）<br>- `xcrun stapler validate`（App & DMG）：均为 **exit 65**（无公证票据） |
| **Chrome Web Store 正式扩展身份** | **BLOCKED（外部发布缺失）** | 候选 App `Info.plist` 中 `NCChromeWebStoreExtensionID` **不存在**；`NotesCopilot-ChromeField-extension.zip`（SHA-256 `b395cca711b4ebf81b6692e54763d85ce9114487b1ffdf9cef5702684b6b68ff`）为可复现打包的待提交包，尚无经 Chrome Web Store 公开核实的正式扩展 ID |
| **DMG 与校验文件** | **PASS（待正式重签）** | `build/host-compat-release-20261220/release-artifacts/NotesCopilot-2.17.0-arm64.dmg`（`hdiutil verify` VALID，SHA-256 `0f7ca9fd4d242158f92380ba2bd7a073ce9095873f2eabccea312085ba53ec87`）；`NotesCopilot-2.17.0-arm64.dmg.sha256` 及 `SHA256SUMS`（6 项产物）`shasum -a 256 -c` 全部 **OK** |
| **上一公开版升级与回退** | **PASS（签名事务夹具）** | - `scripts/check-update-install.sh`：**9/9 PASS**（异常权限/版本/摘要/包名/最低系统/ad-hoc/篡改均拒绝；正常更新启动确认；未确认自动回退并重启旧版）<br>- `scripts/check-model-upgrade.sh`：直接从 `v2.16.2`（`9d7fd51`）和 `v2.16.3`（`02c0799`）源码构建签名更新器，升级至 `2.17.0` 迁移唯一模型副本（`0.655s` / `0.670s`）并在存储不安全时完整回退保留旧资源（**4/4 PASS**） |
| **测试清理核对** | **PASS** | 所有自建 Chrome/WebKit/resident/native-host/updater 进程均已退出（`stillAlive: []`，`pgrep` 无残留）；`/private/tmp/nc-*` 与 `/private/tmp/ncsw.*` 均已清除；`pluginkit` 未新增注册；用户 `/Applications/NotesCopilot.app` 与生产 Chrome profile 未被修改；原前台应用 `com.stablyai.orca` 已恢复；未执行任何发布操作 |

## 6. 当前可发布范围与明确阻断

- **当前可交付范围**：可作为**内部开发签名集成候选（v2.17.0 候选分支 `m0nkee/release-host-compat-2.17.0`）**交付给内部测试或签名发布流程——核心应用无模型、更新器升级/回退、Notes 文档身份、Chrome resident 恢复与前台实时校对/超时保护、以及 Safari 三项已记录缺陷修复与打包结构均已闭环验证。
- **不可直接公开发布的明确阻断**：
  1. **缺少 `Developer ID Application` 证书与 Apple 公证票据**（`spctl` exit 3、`stapler` exit 65），公开发布前须用正式发布身份重签 App/Safari `.appex`/DMG、提交 Apple 公证并重新执行 `spctl`/`stapler` 与升级器验签。
  2. **缺少正式 Chrome Web Store 扩展 ID**（`NCChromeWebStoreExtensionID` 未配置），公开发布 Chrome 扩展连接前须先在 Chrome Web Store 发布扩展包、写入正式 ID 并在干净 Chrome profile 完成商店来源安装验收。
  3. **真实 Safari 前台实机加载与授权未测**，启用 Safari 扩展公开发布前须在可还原的签名测试环境中实机验证扩展启用、站点权限与双窗交接。
