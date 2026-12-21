# NotesCopilot v2.17.1 Patch Release 发布与验证报告

日期：2026-12-21  
工作区：`refine-integration-release`  
发布分支：`release/v2.17.1`  
发布 Tag 与提交：`v2.17.1` → `5061f8d`（基于已发布 `v2.17.0` `84e16f1` + 修复提交 `28cd8c3`）  
GitHub Latest Release：https://github.com/m0nkee/notescopilot/releases/tag/v2.17.1

## 1. 发行产物与校验摘要（无模型包 · Apple Development 签名链）

| 产物 | 大小 | SHA-256 | 下载地址 |
| --- | --- | --- | --- |
| `NotesCopilot-2.17.1-arm64.dmg` | `4,575,261` bytes | `df144715bca26211ef99abc491c7bdd6b3edbf3397b70a0f1a98a4b7e8758562` | https://github.com/m0nkee/notescopilot/releases/download/v2.17.1/NotesCopilot-2.17.1-arm64.dmg |
| `NotesCopilot-2.17.1-arm64.dmg.sha256` | `96` bytes | `a1aef9914558014f70d99f15e4d7801148d51646691318e48b5bef636170c787` | https://github.com/m0nkee/notescopilot/releases/download/v2.17.1/NotesCopilot-2.17.1-arm64.dmg.sha256 |
| `SHA256SUMS` | `199` bytes | `aae88ac62bc6e6d57370e3f857c54bce52722c92795a1fe21701452f014b9c05` | https://github.com/m0nkee/notescopilot/releases/download/v2.17.1/SHA256SUMS |

- **无模型包校验**：`python3 scripts/check-model-free-app.py build/release-v2.17.1/NotesCopilot.app` → `MODEL-FREE APP OK: 12558905 bytes`；`Info.plist` 为 `CFBundleShortVersionString = 2.17.1`、`CFBundleVersion = 32`，不含 `NCChromeFieldDevelopmentBuild` 与伪造的 `NCChromeWebStoreExtensionID`（`--chrome-field-connection-status` 输出 `noRelease`）。
- **签名与公证真实状态（未伪造）**：
  - `codesign --verify --deep --strict --verbose=2`（App & DMG）：**PASS**（`Apple Development: leimonkee@gmail.com (8JFK9W6P92)`，Team `87VJ66K89K`，`valid on disk` / `satisfies its Designated Requirement`）。
  - `spctl -a -vv NotesCopilot.app`：**exit 3**（`rejected`, `origin=Apple Development`）；`spctl -a -t open ... NotesCopilot-2.17.1-arm64.dmg`：**exit 3**。
  - `xcrun stapler validate`（App & DMG）：均为 **exit 65**（无公证票据）。

## 2. 匿名回下载与摘要核对

- 匿名请求 `GET https://api.github.com/repos/m0nkee/notescopilot/releases/latest` 返回 `tag_name: "v2.17.1"`、`draft: false`、`prerelease: false`。
- 匿名 `curl -fsSL` 回下载 3 项资产至隔离目录 `build/release-v2.17.1/anon-download/`：
  - `shasum -a 256 -c NotesCopilot-2.17.1-arm64.dmg.sha256`：**OK**
  - `shasum -a 256 -c SHA256SUMS`：**OK**（2/2 全部匹配）
  - 3 项资产 SHA-256 与本地发布产物逐字节一致
  - `hdiutil verify NotesCopilot-2.17.1-arm64.dmg`：**VALID**

## 3. 隔离应用内升级、重启、数据保留与回滚验证

未修改本机生产 `/Applications/NotesCopilot.app`（仍为 `v2.16.3`，PID `48912` 运行中）及用户数据目录：

1. **真实 `v2.17.0` → 线上 Latest `v2.17.1` 应用内发现、下载、验签与数据保留**：
   - 使用 `v2.17.0`（`84e16f1`）未修改的 `AppUpdater.swift` / `UpdateInstaller.swift` 构建签名隔离 App：
   - `AppUpdater.check()` 发现线上 Latest `v2.17.1`（精确识别 `NotesCopilot-2.17.1-arm64.dmg` 与 `.dmg.sha256`）。
   - `AppUpdater.downloadAndRestart()` 实时下载线上 `v2.17.1` DMG，核对 SHA-256 `df144715...`，通过 `UpdatePackage.prepare()` 校验签名/Team/Designated Requirement/版本，并触发 `terminateForUpdate()`。
   - 篡改校验和在挂载/安装前被 `UpdatePackage.prepare` 拒绝（`checksumMismatch`）。
   - 隔离 `UserDefaults`、`Backups/sentinel.txt`（`b9920702...`）与 `Proofreading/sentinel.txt`（`6f53b27c...`）逐字节完整保留。
2. **完整签名重启升级与未确认自动回滚（`scripts/check-update-install.sh`）**：**9/9 PASS**
   - 7 类非法/篡改/降级/异包名/ad-hoc 包全部拒绝并保留原签名应用。
   - 正常更新路径旧进程退出并在原路径启动新签名应用。
   - 未确认启动路径自动回滚并重新启动原签名旧应用。
3. **旧版内置模型迁移与不安全存储回滚（`scripts/check-model-upgrade.sh`）**：**4/4 PASS**
   - `v2.16.2`（`9d7fd51`）→ `v2.17.1` 迁移唯一模型副本（`0.681s`）并完成事务；存储不安全时完整回滚保留旧资源。
   - `v2.16.3`（`02c0799`）→ `v2.17.1` 迁移唯一模型副本（`0.673s`）并完成事务；存储不安全时完整回滚保留旧资源。

## 4. `v2.17.1`（`5061f8d`）回归证据（状态 UI、Search Input、Autocomplete、模型失败提示、Cold-Load Recovery）

### 4.1 真实前台 Chrome 159（`tests/chrome-field/foreground-status-regression.mjs`）— **9/9 PASS**

在可见正常前台 Google Chrome `159.0.8154.108` 窗口（`frontmost=true`、`hasFocus=true`、`visibility=visible`）下针对 `v2.17.1` 构建验证：

| 验证维度 | 结果 | 实测观测与时延 |
| --- | --- | --- |
| **Search Input + `autocomplete="on"` + 状态 UI（`"这是什么六成"`）** | **PASS** | `<input type="search" autocomplete="on">` 启用后正确经历 `checking` → `checked (no_suggestions)`，0 误标红 |
| **冷启无悬停红线标红 + 未悬停 `Tab` + 安全失焦** | **PASS** | **冷启输入到红线绘制 `1649.8 ms`**（红线框 `32 × 19 px`）；未悬停 `Tab` 原生切焦不改文；失焦后立即清状态与标红 |
| **热态 `role="searchbox"` + `autocomplete="on"` 无悬停红线绘制（n = 10）** | **PASS** | **Min `251.2 ms` · P50 `264.2 ms` · P95 `273.7 ms` · Max `273.7 ms`**（含 180 ms 防抖 + IPC + Core ML 推理 + `rAF` 绘制） |
| **一键插入 / 替换 / 悬停 `Tab` + 一次原生 `⌘Z` 撤销** | **PASS** | `⌃⇧I`、`⌃⇧R`、悬停 `Tab` 均 1 步 `⌘Z` 精确还原 |
| **中文拼音组词 `等待上屏` / 取消 / 提交标红** | **PASS** | 组词态显示 `composing` 并阻断 `⌃⇧I`；取消回退至 `checked`；提交错词后**上屏到标红 `256.0 ms`** |
| **模型失败提示与恢复（`model_unavailable`）** | **PASS** | 损坏 `manifest.json` 显示 `unavailable (model_unavailable)` 且 0 标红；恢复后自动重新标红 |
| **普通写作（`⌃⇧U`）+ 替换 + 一次 `⌘Z` 撤销** | **PASS** | 选区润色写回与 1 步原生撤销全部通过 |
| **密码输入框保护与显式原因** | **PASS** | 按 `⌃⇧E` 不拦截按键、不外发正文，显示 `unavailable (ineligible)` |
| **扩展/原生宿主意外断开与恢复（`disconnected`）** | **PASS** | 断开后立即清标红并显示 `disconnected`；重新授权后恢复标红 |

### 4.2 Resident Cold-Load Recovery（`tests/chrome-field/resident-recovery.mjs`）— **12/12 PASS**

- **Round 1（冷热复用）**：冷启单次加载（`coldMarkerMs = 3493.13 ms`、0 本地 host 加载）、热态 memo 命中与新句推理（`294.2–302.9 ms`、0 本地加载）、`⌃⇧Y` 写回与 1 步撤销（0 本地加载）。
- **Round 2（模型替换与损坏 fail-closed 恢复）**：`manifest.json` inode 替换、`ranker.json` inode 替换、模型目录 inode 替换均确定性单次重载（0 本地回退）；损坏 manifest / 改内容哈希 / 截断 manifest / 损坏 `ranker.json` 均阻断旧 `Tab`、0 预测且恢复后自动重载。
- **Round 3（撤权 / 内存压力 / 12s 超时 / resident 重启）**：在途撤权立即取消并 `309.46 ms` 恢复；warning 压力继续服务（含修复后的 `.warning` 首帧围栏）、critical 压力驱逐拒收、normal 自动恢复；12s 超时（`12500.34 ms`）拒收迟到回包并同端口恢复；resident 退出回退本地、重启后无缝恢复共享模型。

## 5. 公开限制披露与清理核对

1. **无 Developer ID / 未公证**：沿用 `Apple Development` 签名链（Team `87VJ66K89K`），`spctl` exit 3、`stapler` exit 65，已在 Release Notes 明确披露。
2. **`NCChromeWebStoreExtensionID` 仍缺失**：未伪造商店 ID，已在 Release Notes 明确说明 Chrome 扩展当前需使用受支持的手动/已配置安装路径（`tools/chrome-field/README.md` 与 `RELEASE.md`）。
3. **Safari clean-load 限制**：已在 Release Notes 明确写清 Safari 仅完成离屏 WKWebView / Native Wire / Worker 与静态验签验证，干净 macOS Safari 前台扩展加载与站点授权未实机测试。
4. **环境清理**：测试页面、临时挂载卷、临时进程和临时 socket 均已清理，原前台应用已恢复，本机 `/Applications/NotesCopilot.app` 未受影响。
