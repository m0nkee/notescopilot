# Chrome 网页搜索框校对状态与标红缺失根因分析及修复验证报告（事项 48）

日期：2026-12-21  
工作区：`refine-integration-release`  
起点基线：已发布 `v2.17.0`（`HEAD 84e16f1`）  
修复分支：`m0nkee/fix-chrome-field-status-diagnostics`  
宿主环境：macOS 26.5.2 (arm64)、Google Chrome `159.0.8154.108`（磁盘）/ 运行中用户实例 `158.0.8127.38`、当前安装运行 `/Applications/NotesCopilot.app` `v2.16.3`（Build 30）

## 1. 真实前台复现与 7 项根因逐项判定

### 1.1 当前安装环境核查（未改动 `/Applications/NotesCopilot.app` 与用户生产 Chrome Profile）

- **正在运行的 `/Applications/NotesCopilot.app`**（PID `48912`）：实际版本为 **`2.16.3`（Build 30）**，尚未升级到 `v2.17.0`；其 `Info.plist` 不含 `NCChromeWebStoreExtensionID`，且 `2.16.3` 无 `ProofreadStatusPanel`、无 Chrome Native Messaging 宿主、无 `ChromeFieldResidentService`。
- **用户偏好设置（`defaults read local.notescopilot.app`）**：`nc.proofread.enabled = 1`、未暂停、`nc.selai.privacy.mode = blocklist`（仅排除 `com.apple.ActivityMonitor`，未排除 Chrome）。但 `nc.proofread.hosts` 未写入，在 `v2.16.3` 中缺省只覆盖 `["com.apple.Notes", "com.apple.TextEdit"]`（不含 Chrome）；在 `v2.17.0` 中未写入 `hosts` 时缺省 `scope = .global`（允许 Chrome）。
- **用户生产 Chrome Profile（`~/Library/Application Support/Google/Chrome`）**：未安装 NotesCopilot Chrome 扩展；`~/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.notescopilot.chrome_field.json` 不存在；运行中的 Chrome 进程版本为 `158.0.8127.38`（磁盘已自动更新至 `159.0.8154.108`，尚未重启；扩展 `manifest.json` 要求 `minimum_chrome_version: "159"`）。
- **本地校对模型**：`~/Library/Application Support/NotesCopilot/ProofreadingModels/macbert-csc-domain-context-v3-9553b3cea5096e02793fa32dbfe1df8bfba39f67dba504685a2f280c01ce91ec` 15 个文件完整、SHA-256 匹配。

### 1.2 `v2.17.0`（HEAD `84e16f1`）真实前台 Chrome 159 基线复现

在隔离配置启动可见正常前台 Google Chrome `159.0.8154.108` 窗口（`NSWorkspace.frontmostApplication` + `CGWindowListCopyWindowInfo` + `document.hasFocus() === true` + `visibilityState === 'visible'`），分别测试桌面 AX 与独立加载测试扩展：

1. **桌面 AX 路径（无 Chrome 扩展接管）**：
   - `<input type="search">` 与 `<input type="text" role="searchbox">` 均被 Chrome 暴露为 `AXRole=AXTextField`、`AXSubrole=AXSearchField`，命中 `ProofreadFieldPolicy.isPrivate`（`.privateField`），被 `LiveProofread.rejectFocusedEditor` 静默隐藏状态面板。
   - 普通 `<input type="text">` 与 `<textarea>` 的 `AXMarkedTextRange`、`AXTextInputMarkedRange`、`AXMarkedTextMarkerRange` 在 Chrome 159 下全部返回 `-25212`（`kAXErrorNoValue`）；当系统处于中文输入法（`chineseIME`）时，`ProofreadFieldPolicy.composition` 必返回 `.unknown`（`compositionUnknown`），原代码在 `pauseForComposition` 与 `refreshCheckLayout` 中直接 `statusPanel.hide()`，导致用户完全看不到状态或提示。
2. **独立测试扩展路径（`tools/chrome-field/extension`，`84e16f1` 基线）**：
   - `<input id="web-search" type="search">` 输入 `"这是什么六成"`：`ordinary()` 仅允许 `type === 'text'`，按 `Ctrl+Shift+E` 静默无响应（0 状态节点、0 提示、0 标红）。
   - `<input id="text-search" type="text" role="searchbox" autocomplete="on">` 输入 `"这是什么六成"`：`ordinary()` 拒绝 `autocomplete="on"`，同样静默无响应。
   - 普通 `<input id="ordinary-text" type="text">` 输入 `"这是什么六成"`：resident Core ML 实际执行了推理（`length=6`，`model-predict finished count=1`），但原始候选项 `成->程` 置信度仅 `0.617`（explicit `0.757`，带问号 `0.848`），全部低于默认阈值 `0.88`，过滤后为 0 条建议；而 `field.js` 没有任何“校对中 / 已检查 · 无建议”持续状态 UI，导致页面空白。
   - 普通 `<input id="ordinary-text" type="text">` 输入确凿错词 `"审批留成需要重新确认。"`（`留成->流程 conf=0.984`）：未移动鼠标悬停时 `suggestionNodes=0`、`underlineNodes=0`；即使悬停也仅显示黑底文字 tooltip，无错词标红；中文拼音组词（`compositionstart`/`compositionupdate`）时无“等待上屏”提示。

### 1.3 七项排查维度明确判定表

| 排查维度 | 是否命中 | 类别 | 实证结论 |
| --- | --- | --- | --- |
| 1. **Chrome 扩展未接管** | **命中（主因）** | 安装 / 配置 | 生产 Chrome 未安装扩展且无 Native Messaging 注册文件；且 `/Applications/NotesCopilot.app` 仍在运行 `v2.16.3`（无 Chrome 扩展连接）。无扩展时退回 Chrome AX，受搜索框跳过与缺失 `AXMarkedTextRange` 限制无法在中文输入法下校对。 |
| 2. **设置关闭** | **部分命中（仅旧版默认范围）** | 安装 / 配置 | `nc.proofread.enabled = 1`、未暂停、隐私黑名单未排除 Chrome；但因 `nc.proofread.hosts` 未持久化，旧版 `v2.16.3` 缺省仅对 Notes/TextEdit 生效（`v2.17.0` 缺省为全局生效）。 |
| 3. **`NCChromeWebStoreExtensionID` 缺失** | **命中（发行阻断）** | 外部发布依赖 | `Info.plist` 与已安装 App 均无 `NCChromeWebStoreExtensionID`，`--chrome-field-connection-status` 返回 `noRelease`，`ChromeFieldResidentService.startIfConfigured()` 返回 `nil`，正式构建无法在设置中启用 Chrome 连接。需外部先在 Chrome Web Store 上架扩展并回填核实的 32 位正式 ID。 |
| 4. **本地模型未就绪** | **本机未命中（模型已就绪）；代码缺少透传** | 代码缺陷 | 本机模型包完整可用；但原 `ChromeFieldNativeHost.analyze()` 吞掉模型缺失/校验失败异常并统一回 `edit: null`，与“已检查无建议”完全混淆，网页端无法显示模型未就绪原因。 |
| 5. **中文拼音仍在组词** | **代码中存在静默缺口** | 代码缺陷 | 扩展 `field.js` 组词态仅清空建议，不显示“等待上屏”；桌面 AX 在 Chrome 中文输入法下因无 `AXMarkedTextRange` 恒判 `compositionUnknown` 并隐藏状态徽标。 |
| 6. **结果无建议** | **命中（`"这是什么六成"` 模型低置信度过滤）** | 模型输出 + UI 缺口 | MacBERT 对 `"这是什么六成"` 仅输出 `成->程 conf=0.617`（< 阈值 `0.88`），过滤后 0 建议（对比 `"审批留成需要重新确认。"` 输出 `留成->流程 conf=0.984`）。因无“已检查 · 无建议”状态 UI，用户无从判断是否已校对。 |
| 7. **状态 UI 丢失** | **命中（核心代码缺陷）** | 代码缺陷 | 扩展无持续状态徽标（等待上屏 / 校对中 / 已检查 / 模型未就绪 / 扩展断开 / 受保护字段原因），错词无默认可见红线标红与建议，普通网页 `<input type="search">` 与 `autocomplete="on"` 被静默拒绝；桌面端启动日志、菜单栏与「检查当前应用」缺少 Chrome 连接/缺失商店 ID 诊断提示。 |

> **联调中额外捕获并修复的并发缺陷**：在系统内存压力为 `.warning` 时，`ChromeFieldResidentService` 初始化后异步收到首次 `.warning` 压力事件会刷新 `RuntimeFence.generation`，误将首个在途冷启校对以 `denied` 取消。修复为区分 `focusGeneration`（焦点/休眠/critical 压力围栏）与 `cacheGeneration`（包含 warning 切换的缓存版本号），既保留 warning 模式切换缓存失效语义，又避免冷启请求被误杀。

## 2. 修复内容

1. **网页扩展状态 UI、错词标红与普通网页搜索框支持**（`tools/chrome-field/extension/field.js`、`tools/chrome-field/extension/worker.js`）：
   - `ordinary()` 在保留全部密码/表单/敏感词/只读/禁用/`spellcheck=false`/`contenteditable`/敏感 `autocomplete` 排除前提下，支持普通网页 `<input type="search">` 与常规 `autocomplete="on"`；对受保护/只读/密码控件按 `Ctrl+Shift+E` 时不拦截按键（不调用 `preventDefault`），显式显示不可用原因。
   - 新增非交互、关闭 Shadow DOM 的字段状态徽标（`.notescopilot-chrome-state`），完整呈现：`等待上屏`（`composing`）、`连接校对中…`（`connecting`）、`校对中…`（`checking`）、`已检查 · 无建议` / `已启用 · 输入中文后校对`（`checked`）、`原词 → 替换词 · 悬停 Tab / Ctrl+Shift+I`（`suggestion`），以及明确不可用原因（`model_unavailable`、`memory_pressure`、`paused`/`privacy`/`unregistered`/`denied`、`timeout`、`ineligible`、`disconnected`）。
   - 发现错词时**无需鼠标悬停**即通过离屏镜像排版计算绘制错词红线标红（`.notescopilot-chrome-underline`）并展示建议状态；**严格保留**主动悬停后显示 `.notescopilot-chrome-suggestion` 才允许平按 `Tab` 接受建议的安全边界，未悬停时 `Tab` 照常切换焦点。
   - 保留一键插入（`Ctrl+Shift+I`）、替换（`Ctrl+Shift+R`）、普通写作（`Ctrl+Shift+U`）、悬停 `Tab`、1 步原生 `Cmd+Z` 撤销、安全失焦/切标签/导航立即清标红与状态，以及中文 IME 组词提交/取消与同回合 `Tab` 防护。
   - `worker.js` 在非主动关闭导致 `native.onDisconnect` 时向页面透传 `host-disconnected`，在 12 秒请求超时时透传 `status: 'timeout'`。
2. **本机宿主与常驻服务状态透传**（`src/ChromeFieldNativeHost.swift`、`src/ChromeFieldResidentService.swift`）：
   - `Reply` 向下兼容新增 `status`（`checked` / `model_unavailable` / `memory_pressure` / `denied`），`ownership-held` 拒收时附带 `reason`（`unregistered` / `paused` / `privacy` / `busy`）。
   - `ChromeFieldResidentReply.Status` 区分 `modelUnavailable`、`memoryPressure` 与 `denied`，损坏/缺失模型继续 fail-closed（0 本地回退预测）同时向网页端准确回报 `model_unavailable`。
   - 修复 `RuntimeFence` 区分 `focusGeneration` 与 `cacheGeneration`，消除系统 `.warning` 内存压力首帧误取消冷启请求问题。
3. **启动诊断与用户可见配置提示**（`src/main.swift`、`src/ChromeFieldRegistration.swift`、`src/ChromeFieldSettingsView.swift`、`src/ProofreadModelStore.swift`、`src/LiveProofread.swift`、`src/Views.swift`、`resources/zh-Hans.lproj/Localizable.strings`）：
   - `AppDelegate.startupState()` 启动日志新增 `appVersion`、`accessibilityTrusted`、`proofreadEnabled`、`proofreadScope`、`proofreadModelPhase`、`chromeConnectionState`、`chromeWebStoreExtensionIDConfigured`、`chromeResidentServiceRunning`；缺失 `NCChromeWebStoreExtensionID` 时明确写启动诊断日志。
   - 菜单栏状态行、「检查当前应用（Check Current App）」与「设置 → Chrome 网页字段」卡片明确展示本地模型状态、Chrome 连接状态及正式 Chrome Web Store 扩展 ID（`NCChromeWebStoreExtensionID`）外部依赖说明。
   - 无扩展退回 Chrome 桌面 AX 且中文输入法下判为 `compositionUnknown` 时保留边缘状态徽标，不再静默隐藏。

## 3. 分层回归验证证据

### 3.1 真实前台 Chrome 159（Real Foreground，非 headless）

执行脚本：`tests/chrome-field/foreground-status-regression.mjs`（独立测试扩展 + 签名 `ChromeFixture.app` + 已验证本机 MacBERT 模型，可见正常窗口，`frontmost=true`、`hasFocus=true`、`visibility=visible`），**9/9 全部通过**：

| 用例 | 结果 | 实测观测与耗时 |
| --- | --- | --- |
| 1. `<input type="search">` 输入 `"这是什么六成"` | **PASS** | `checking` → `checked (no_suggestions)`，0 误标红 |
| 2. 冷启输入 `"冷启审批留成需要重新确认。"` 无悬停标红 + 未悬停 Tab + 安全失焦 | **PASS** | **冷启输入到红线绘制：`1701.3 ms`**，红线框 `32 × 19 px`；未悬停 `Tab` 仅切换焦点不改文；失焦后标红与状态立即清除 |
| 3. 热态 `<input type="text" role="searchbox">` 无悬停标红耗时（n = 10 独立句） | **PASS** | **Min `247.7 ms` · P50 `262.7 ms` · P95 `281.3 ms` · Max `281.3 ms`**（含 180 ms 防抖 + IPC + Core ML 推理 + `rAF` 红线绘制） |
| 4. 一键插入（`⌃⇧I`）、替换（`⌃⇧R`）、悬停 `Tab` 与一次原生 `⌘Z` 撤销 | **PASS** | 3 种写入均 1 步 `⌘Z` 精确还原 |
| 5. 中文拼音组词（`等待上屏`）、拼音取消与拼音提交标红 | **PASS** | 组词态显示 `composing`（等待上屏）并阻断 `⌃⇧I`；取消后清状态回 `checked`；提交错词后**上屏到标红耗时：`255.8 ms`** |
| 6. 本地模型未就绪/损坏与恢复 | **PASS** | 损坏 `manifest.json` 显示 `unavailable (model_unavailable)` 且 0 标红；恢复后自动恢复标红 |
| 7. 普通写作（`⌃⇧U`）+ 替换 + 一次 `⌘Z` 撤销 | **PASS** | 前台 Chrome 选区润色写回并 1 步 `⌘Z` 还原 |
| 8. 密码输入框保护与显式不可用原因 | **PASS** | 显示 `unavailable (ineligible)`，不拦截快捷键、不外发正文、0 标红 |
| 9. 扩展/原生宿主意外断开与重新启用恢复 | **PASS** | 终止 native host 后页面立即显示 `disconnected` 并清标红；重新授权后立即恢复标红 |

清理核对：`stillAlive: []`、`serverListening: false`、原前台应用 `com.stablyai.orca` 已恢复。

### 3.2 Headless / 隔离 Chrome 与离屏自动化回归

| 套件 | 层次 | 结果 |
| --- | --- | --- |
| `tests/chrome-field/resident-recovery.mjs`（3 轮全量） | Headless Chrome 159 | **12/12 PASS**（含冷热复用、inode 替换、3 类损坏 fail-closed 恢复、warning/critical/normal 压力恢复、12s 超时恢复、resident 重启） |
| `scripts/check-chrome-field-release.sh` | Headless Chrome 159 + 静态打包 | **12/12 PASS**（`noRelease`、ZIP 字节可复现校验 `08b23ba5...`、SwiftUI 设置页渲染、冲突保护与修复） |
| `tests/chrome-field/run.mjs`（`real` + `writing`） | Headless Chrome 159 | **33/33 PASS**（0 失败；含静止指针重排不触发 Tab、原生 I/A/R、普通写作、1 步撤销、边界拒绝） |
| `tests/safari-field/run-webkit.sh` + `worker-test.mjs` | 离屏 WKWebView / Node | **Native wire 30/30 + WebKit model 8/8 + WebKit fixed 8/8 + Worker 15/15 PASS** |
| `tests/chrome-field/field-ime-staleness.test.mjs` | Node VM 单元测试 | **4/4 PASS**（含新增状态 UI、标红、搜索框、模型未就绪、断开、密码框与安全失焦） |
| `scripts/run-tests.sh`（`proofread-status-tests`、`proofread-inline-tests`、`proofread-tests`、`selai-tests`、`writeback-tests`） | Swift 自动化 | **54/54 + 365/365 + 32/32 + 129/129 + 214/214 全部 PASS** |
| `scripts/check-startup.sh`（启动诊断项） | AppKit 生命周期 | 新增启动诊断断言 **PASS**（输出 `chromeConnectionState=noRelease`、`chromeWebStoreExtensionIDConfigured=false`、`proofreadModelPhase` 等；后台运行时 7 项既有的前台焦点/Services UI 用例为非本次改动环境差异） |
| 应用构建校验（`build.sh` + `check-model-free-app.py` + `codesign --verify --deep --strict`） | 构建与签名 | **PASS**（`MODEL-FREE APP OK: 12599048 bytes`，开发签名有效，`--chrome-field-connection-status` 输出 `noRelease`） |

## 4. 是否需要新版本发布与外部依赖说明（本次未发布）

- **是否需要新版本发布**：**需要**（建议规划补丁版本如 `v2.17.1`），原因有二：
  1. 本次包含真实代码修复（普通网页输入框/搜索框持续状态 UI、无需悬停的错词标红与建议、模型未就绪/扩展断开/受保护原因透传、resident warning 内存压力首帧误取消修复、以及启动/菜单栏/设置页诊断提示）。
  2. 用户本机 `/Applications/NotesCopilot.app` 当前仍在运行旧版 `v2.16.3`（无 Chrome 扩展连接与状态面板），需通过新版安装或更新替换。
- **公开发布前仍需满足的外部依赖（本次不直接发布）**：
  1. **Chrome Web Store 正式扩展 ID**：需先向 Chrome Web Store 提交并审核上架扩展 ZIP，将核实的 32 位公开扩展 ID 写入受版本控制的 `Info.plist`（`NCChromeWebStoreExtensionID`）后重新打包并做商店来源实测。
  2. **正式发布签名与公证**：需使用 `Developer ID Application` 证书重签 App/DMG 并完成 Apple 公证（`spctl` / `stapler` 验签通过）。
  3. **用户端前置步骤**：重启 Chrome 使其从运行中的 `158.0.8127.38` 切换至已下载的 `159.0.8154.108` 以上版本，安装正式商店扩展并在设置中启用 Chrome 连接。
