# NotesCopilot v2.18.0 Release 发布与实机验收报告

日期：2026-12-24  
工作区：`remove-auto-proofreading`  
发布分支：`release/v2.18.0`  
发布 Tag 与提交：`v2.18.0` → `7457992`（基于 `release/v2.17.1` `5090e45` + 移除自动校对提交 `74360e8`）  
GitHub Latest Release：https://github.com/m0nkee/notescopilot/releases/tag/v2.18.0

## 1. 发行产物与校验摘要（无自动校对 / 无模型 · Apple Development 签名链）

| 产物 | 大小 | SHA-256 | 下载地址 |
| --- | --- | --- | --- |
| `NotesCopilot-2.18.0-arm64.dmg` | `4,154,781` bytes | `55019d71a47738e071bdff41885456c3a92da876a32d2f644417cf584253c344` | https://github.com/m0nkee/notescopilot/releases/download/v2.18.0/NotesCopilot-2.18.0-arm64.dmg |
| `NotesCopilot-2.18.0-arm64.dmg.sha256` | `96` bytes | `5eed63de89ebe2a98353536fa5b2b692b22b5be453123fe6bb9a5a884a6f93fd` | https://github.com/m0nkee/notescopilot/releases/download/v2.18.0/NotesCopilot-2.18.0-arm64.dmg.sha256 |
| `SHA256SUMS` | `199` bytes | `55e7a2439439f7b034ed2a35e22bd01698428107f20981e3a8a5614545587051` | https://github.com/m0nkee/notescopilot/releases/download/v2.18.0/SHA256SUMS |

- **应用包体与资源净度**：`NotesCopilot.app`（`9,704 KB`，`arm64`），`CFBundleShortVersionString = 2.18.0`、`CFBundleVersion = 33`，应用包内不含任何 `*proofread*` 或 `*.mlmodel*` 文件，不含 `NCChromeFieldDevelopmentBuild` 与伪造的 `NCChromeWebStoreExtensionID`（`--chrome-field-connection-status` 输出 `noRelease`）。
- **签名与公证真实状态（未伪造）**：
  - `codesign --verify --deep --strict --verbose=2`（App & DMG）：**PASS**（`Apple Development: leimonkee@gmail.com (8JFK9W6P92)`，Team `87VJ66K89K`，`valid on disk` / `satisfies its Designated Requirement`）。
  - `spctl -a -vv NotesCopilot.app`：**exit 3**（`rejected`, `origin=Apple Development`）；`spctl -a -t open --context context:primary-signature -vv NotesCopilot-2.18.0-arm64.dmg`：**exit 3**。
  - `xcrun stapler validate`（App & DMG）：均为 **exit 65**（无公证票据）。

## 2. 分层实测结果（严格区分真实前台 / 浏览器前台测试宿主 / 离屏隔离）

### 2.1 真实 Mac 前台——正式签名候选包（`NotesCopilot.app` `v2.18.0` build 33，真实 HID 键盘事件与系统简体拼音 `SCIM.ITABC`）

在获得明确授权并确认原安装实例 `/Applications/NotesCopilot.app`（`v2.17.1`）无在屏窗口后，仅在实机前台测试窗口内向其发送正常退出请求，测试结束自动从原路径恢复运行。候选包使用隔离 `HOME`/`CFFIXED_USER_HOME`、本地回环 `127.0.0.1` LLM 端点及 `NSArgumentDomain` 覆盖（浏览器与拼音复核阶段叠加 `sandbox-exec` 禁止写入真实 `~/Library` 与 `/Applications`），实测覆盖**新装**与**从 `v2.17.1` 沿用旧配置且 `nc.proofread.enabled=YES, scope=global, allEditors=YES, review=YES` 的升级**：

| 场景与宿主 | 配置模式 | 自动检查 / 状态 / 红线 / 悬停 / 模型 | 系统拼音 / 输入 / 粘贴 / 切焦 / 原生 Tab | 保留的手动工具与安全护栏 |
| --- | --- | --- | --- | --- |
| **启动诊断** | 新装 + 旧配置升级 | `appVersion=2.18.0`、`accessibilityTrusted=true`、无任何 `proofread*` 与 `chromeResidentServiceRunning` 字段；新装零 `Proofreading*` 目录；升级保留隔离 `ProofreadingModels/sentinel.txt` 与 `Proofreading/feedback.json` | — | `hotkeyStatus=0`、AX 斜杠通道与选区写作工具正常启动 |
| **TextEdit（自建文稿）** | 新装 | 0 候选覆盖/状态/红线窗、0 自动请求、0 模型加载 | `SCIM.ITABC` 组词 `markedRange=[0, 7]` + 上屏、ABC 连续输入、`⌘V` 粘贴、原生 `Tab` 插入 `\t` 并 `⌘Z` 撤销 | — |
| **Apple Notes（自建专用笔记 `NC-v2.18.0-*`）** | 旧自动校对开启升级 | 0 候选覆盖/状态/红线窗、0 自动请求、0 模型加载 | `SCIM.ITABC` 组词 `markedRange=[31, 7]` + 上屏 `审批`、连续输入 `留成需要重新确认。`、粘贴、切焦 Finder 后返回、原生 `Tab` 插入 `\t` 并 `⌘Z` 撤销 | 双按 `M` 选区 AI（`P` 校对 → 回环请求 → `E`/`Esc`/`O`/`D`/`C` 复制核验 → `R` 维持 `dd5eb3e` 不改原文）；`/insert ` 触发斜杠通道并按 `1bb67e8` 保留 `/insert` 命令文本；`/polish ` 弹出建议菜单并触发回环请求 |
| **TextEdit（自建文稿）** | 旧自动校对开启升级 | 0 候选覆盖/状态/红线窗、0 自动请求 | 输入、粘贴、原生 `Tab` 插入 `\t` 并 `⌘Z` 撤销 | 双按 `M` 选区 AI（`T` 翻译 → 回环请求 → `C` 复制核验 → `R` 维持 `dd5eb3e` 不改原文） |
| **Safari 网页（自建临时窗 `127.0.0.1/field`，通用 AX 路径）** | 旧自动校对开启升级 | 0 候选覆盖/状态/红线窗、0 自动请求 | `SCIM.ITABC` 组词 `markedRange=[0, 7]` + 上屏 `审批`、输入 `留成需要重新确认。`、粘贴 `Safari粘贴。`、切焦 Finder 返回、原生 `Tab` 依次切入 `#search`（`AXSearchField`）→ `#multi`（`AXTextArea`） | 双按 `M` 选区 AI（`P` 校对 → 回环请求 → `C` 复制核验 → `R` 维持 `dd5eb3e` 不改原文） |
| **Chrome 159 网页（隔离配置可见前台窗，无扩展，通用 AX 路径）** | 旧自动校对开启升级 | 0 候选覆盖/状态/红线窗、0 自动请求 | `SCIM.ITABC` 上屏 `审批`、输入 `留成需要重新确认。`、粘贴 `Chrome粘贴。`、切焦 Finder 返回、原生 `Tab` 依次切入 `#search` → `#multi` | 双按 `M` 选区 AI（`P` 校对 → 回环请求 → `C` 复制核验 → `R` 维持 `dd5eb3e` 不改原文） |

### 2.2 可见前台 Chrome 159 浏览器——仅写作扩展 + 测试宿主（`ChromeFixture` + CDP `Input.*`）

> 明确边界：本项在可见前台 Google Chrome `159.0.8154.113` 窗口（`document.hasFocus() === true`、`visibilityState === 'visible'`）中使用隔离加载的 `tools/chrome-field/extension`、测试宿主 `ChromeFixture.app` 与 CDP `Input.*` 驱动，用于验证仅写作扩展前台交互，**不作为商店正式扩展或系统拼音输入法的独立证明**。

- `real-fg-chrome-ext-no-auto-check-pinyin-tab`：**PASS**（`⌃⇧E` 启用 `#single` 与 `#search`，CDP IME 组词与提交、悬停与切焦全程 0 `.notescopilot-chrome-underline` / 0 `.notescopilot-chrome-suggestion` / 0 `.notescopilot-chrome-state`、0 自动请求，原生 `Tab` 正常切焦 `#single → #search → #multi`）。
- `real-fg-chrome-ext-manual-R-and-1step-undo`：**PASS**（`⌃⇧U` → 原生写作面板 `P` → `R` 经受信任 `insertText` 精确替换为 `前。前台手动写作修订稿。后。` → 1 步原生 `⌘Z` 精确还原）。
- `real-fg-chrome-ext-manual-A-and-1step-undo`：**PASS**（`⌃⇧U` → `R` 润色 → `A` 追加至选区末尾 → 1 步原生 `⌘Z` 精确还原）。

### 2.3 离屏 / Headless / 自动化回归套件（基于同一代码基线 `74360e8` / `v2.18.0`）

| 套件 | 结果 | 关键覆盖 |
| --- | --- | --- |
| `scripts/run-tests.sh`（10 套 Swift 核心回归） | **10/10 PASS** | `selai-tests`（含旧 `nc.proofread.*` 忽略与保留）、`slashgroup-tests`、`template-tests`、`urltitle-tests`、`writeback-tests`（208/208）、`template-runner-tests`、`chat-tests`、`library-tests`、`product-tests`、`update-tests`（78/78） |
| `scripts/run-tests.sh writeback-host-fixtures` | **PASS** | AppKit + WKWebView 离屏与隐藏窗写回护栏 |
| `scripts/check-ui.sh` / `scripts/check-startup.sh` | **27/27** / **176/176 PASS** | 原生布局、启动生命周期、Services、离屏结果预览与旧 `nc.proofread.*` 回归 |
| `tests/result-write-capability/run.py` / `tests/services-writeback/run.py` | **17/17** / **45/45 PASS** | 写回能力门槛与系统服务通道 |
| `node --test tests/chrome-field/field-ime-staleness.test.mjs tests/safari-field/worker-test.mjs` | **15/15 PASS** | 仅写作扩展输入/拼音/粘贴/切焦/原生 `Tab`、单源撤权、旧校对检查包静默忽略 |
| `scripts/check-chrome-field-release.sh`（真实无头 Chrome `159.0.8154.113`） | **14/14 PASS** | `noRelease`、非开发者模式拒绝 unpacked、独立注册/断连/修复/移位/升级、旧校对包静默断连、无残留进程清理 |
| `tests/chrome-field/run.mjs`（真实无头 Chrome `159.0.8154.113`） | **7/7 PASS** | 无自动检查与原生 `Tab`、`R`/`I`/`A`、追问、多行光标插入、空框起草、1 步 `⌘Z`、IME/改选区/页面静默变更取消 |
| `tests/safari-field/run-webkit.sh` + `run-writing.mjs`（标准 & `--legacy`）+ `tools/safari-field/build-macos.sh` | **Wire PASS · 11/11 · 11/11 · `SAFARI BUILD OK`** | Safari Native Wire、离屏 WKWebView 仅写作单步撤销与旧消息兼容、内嵌 `.appex` 严格 `codesign` 打包 |

## 3. 匿名回下载、镜像与签名核验

- 匿名请求 `GET https://api.github.com/repos/m0nkee/notescopilot/releases/latest` 返回 `tag_name: "v2.18.0"`、`draft: false`、`prerelease: false`，3 项资产 URL 与发布一致。
- 匿名 `curl -fsSL` 回下载 3 项资产至临时隔离目录：
  - `shasum -a 256 -c NotesCopilot-2.18.0-arm64.dmg.sha256`：**OK**
  - `shasum -a 256 -c SHA256SUMS`：**OK**（2/2 匹配）
  - 3 项资产与本地构建产物 `cmp -s` 逐字节一致
  - `codesign --verify --strict --verbose=2 NotesCopilot-2.18.0-arm64.dmg`：**valid on disk / satisfies its Designated Requirement**
  - `hdiutil verify NotesCopilot-2.18.0-arm64.dmg`：**VALID**
  - 只读挂载后确认 `/Applications` 软链接、`CFBundleShortVersionString = 2.18.0`、`CFBundleVersion = 33`、`lipo -archs = arm64`、`codesign --verify --deep --strict` 通过、`diff -rq` 与本地 `NotesCopilot.app` 一致，随后干净卸载。

## 4. 隔离原版 `v2.17.1` → 线上 Latest `v2.18.0` 应用内更新、重启、数据保留与回滚

未触碰本机 `/Applications/NotesCopilot.app` 与用户数据目录：

1. **真实 `v2.17.1`（`5061f8d`）→ 线上 Latest `v2.18.0` 应用内更新、重启与数据保留**：
   - 从 `5061f8d` 导出原始 `v2.17.1` 更新器源码（`AppUpdater.swift`、`UpdateInstaller.swift` 等）构建签名隔离应用，预置隔离 `nc.proofread.enabled=true`、`scope="global"` 及 `Backups/sentinel.txt`、`ProofreadingModels/sentinel.txt`、`Proofreading/feedback.json`。
   - `AppUpdater.check(userInitiated: true)` 线上发现 `v2.18.0`（`https://github.com/m0nkee/notescopilot/releases/download/v2.18.0/NotesCopilot-2.18.0-arm64.dmg`）。
   - 篡改 DMG/校验和在挂载安装前被 `UpdatePackage.prepare` 拒绝（`TAMPERED_REJECTED=checksumMismatch`）。
   - `AppUpdater.downloadAndRestart()` 下载线上 `v2.18.0` DMG 与 `.sha256`、通过验签与版本校验、由 `UpdateInstaller` 原子替换隔离应用并成功重启为 `2.18.0`（build `33`，`PID 68563`，`codesign --verify --deep --strict` 通过）。
   - 隔离 `Backups/sentinel.txt`、`ProofreadingModels/sentinel.txt`、`Proofreading/feedback.json` 与旧偏好设置全部逐字节保留，测试后终止该隔离进程并清理目录。
2. **完整签名更新拒收矩阵与未确认自动回滚（`scripts/check-update-install.sh`）**：**9/9 PASS**
   - 7 类非法/篡改/异包名/高系统版本/ad-hoc/可写权限包全部拒绝并保留原签名应用。
   - 正常签名更新完成原路径替换与重启；未确认启动自动回滚并重新拉起原签名旧版。

## 5. 旧扩展兼容影响、局限与清理核对

- **旧扩展兼容与同步更新建议**：旧版 Chrome 扩展发出的实时校对包与 `⌃⇧Y` 请求会被 `v2.18.0` 宿主直接拒绝断连；旧版 Safari 扩展的 `check`/`poll` 返回 `{granted: false}` 且不执行推理。曾手动安装旧扩展的用户应同步更新为本仓库 `tools/chrome-field/extension` / `tools/safari-field/extension` 最新仅写作版本。
- **未测项与局限**：
  1. 无 Developer ID 证书与 Apple 公证票据（`spctl` exit 3、`stapler` exit 65），已在 GitHub Release 说明中明确披露。
  2. 正式 Chrome Web Store 扩展 ID（`NCChromeWebStoreExtensionID`）仍缺失（`noRelease`），未执行 Chrome Web Store 商店来源安装验收。
  3. Safari Web Extension `.appex` 的干净 macOS 前台扩展加载、站点权限授予与双窗交接未实机测试（仅完成 Safari 网页 AX 路径真实前台实测及 `.appex` 离屏 WKWebView / Native Wire / Worker / 严格签名打包校验）。
  4. 未单独使用物理硬件键盘或第三方输入法实测（真实前台覆盖 macOS HID 事件与系统 ABC / 简体拼音 `SCIM.ITABC`）。
- **环境与清理核对**：
  - 自建苹果备忘录测试笔记已从「备忘录」及「最近删除」彻底清理（剩余 `0`）；自建 TextEdit 文稿、临时 Safari 窗口、临时 Chrome 配置、临时 DMG 挂载与 `build/` 目录均已清除。
  - 原 `/Applications/NotesCopilot.app`（`v2.17.1`）文件、本机已有模型目录与用户设置保持未改，测试结束后已按原路径自动恢复运行并恢复系统输入法（`SCIM.ITABC`）、剪贴板与桌面状态。
