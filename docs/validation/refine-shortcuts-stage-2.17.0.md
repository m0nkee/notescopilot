# 2.17.0（31）快捷键集成阶段复验

签名成品对应源码提交 `b675e2432f28b3b41fd5e110132c61fdb88bb975`。该提交的唯一父提交为 `3abe633232f64ab3616000ebbc53fa3d6a9e6df8`，集成分支已快进。后台更新夹具修订为 `fe013ca0aef3eb60bf2b9b830413a7e616d5d6be`，生产源码和成品载荷仍对应前述快进提交。本轮完成时尚未接到新的快捷键提交，成品作为阶段对照。 [源码记录](../../build/refine-shortcuts-stage-20261219/evidence/source-commit.log) · [历史签名对照](../../build/refine-signed-candidate-20261219/REPORT.md)

## 后台升级阻塞

同一个 Apple Development 签名的 `LSBackgroundOnly` 夹具使用相同的合成参数和临时配置目录。旧隔离策略、加强个人路径隔离、分别省去当前进程的 Apple Event 拒绝或偏好服务拒绝，以及省去 `CFFIXED_USER_HOME` 的五组试验，`NSWorkspace` 和 `open -g -n -j --args` 都实际启动了独立子进程，每路均收到 0/3 个参数。普通非交互启动使用同一个临时配置，两路各收到 3/3。直接执行对照 6/6 次各收到 3/3。macOS 26.5 SDK 的 `NSWorkspace.h` 明确注明，沙箱内调用会忽略 `arguments`。这些结果定位到夹具调用环境，无需修改生产更新器或两版旧更新器。 [原始矩阵](../../build/refine-shortcuts-stage-20261219/evidence/launch-matrix.json) · [SDK 声明](../../build/refine-shortcuts-stage-20261219/evidence/sdk-launch-arguments.txt) · [可复跑探针](../../build/refine-shortcuts-stage-20261219/background_probe.py)

修订后的签名事务用封装在合成包中的路径约束、私有临时存储、临时父进程配置和后台启动方式运行。签名沿用已匹配真实旧包的 Apple Development 身份，签名子进程使用常规登录环境和空标准输入。新版必须通过 LaunchServices 在交换后的原路径启动并提交回执，再计入事务成功。旧版两个发布标签均与固定提交交叉复校，独立编译，用各自只读已验签镜像里的真实模型。安装、签名与回退核对持续由项目现有代码执行。 [旧版原生验包](../../build/refine-shortcuts-stage-20261219/evidence/legacy.json) · [项目夹具](../../scripts/check-model-upgrade.sh)

| 项目 | 结果 |
| --- | --- |
| 通用签名安装事务 | 9/9。七项拒绝涵盖 ad hoc 签名与篡改密封资源，另有原路径正向更新和不提交回执后的原签名回退。 [原始日志](../../build/refine-shortcuts-stage-20261219/evidence/update-install.log) |
| v2.16.2（29）和 v2.16.3（30）到 2.17.0（31）的后台模型事务 | 4/4。正向均在回执前保全模型目录全部文件，耗时分别为 0.520 秒与 0.583 秒，交换后确认新版身份及事务清理。两版均实测拒绝符号链接存储并回退，逐文件比对原模型，核验原可执行文件 SHA-256 和原包严格签名，危险路径无写入。 [固定发布提交复跑](../../build/refine-shortcuts-stage-20261219/evidence-pinned/model-upgrade.log) |
| 两个真实旧发行包对新成品的验包 | 2/2 通过原版 `validatePackage` 和旧版指定签名要求。正确 DMG 经原版 `UpdatePackage.prepare` 均抵达已安装程序进程身份关口，错误 SHA-256 均被拒绝。 [真实旧包](../../build/refine-shortcuts-stage-20261219/evidence/legacy.json) |

## 快捷键与 Undo

| 路径 | 独立复验和源码核对 |
| --- | --- |
| 选区、起草和追问 | 结果命令态处理 `I/R` 与 `A`，编辑或输入追问时走 `⌃⇧⌘I/R`。替换需要原选区，插入保留原文。结果预览 63/63 覆盖手改稿、连续追问和无写回绑定的 Services。 |
| 斜杠与主面板 | 产出确认稿的斜杠分支先绑定原位置，再把完整结果交给预览。正在生成或中断的稿件没有写回绑定。模板和原生格式有自己的直接执行路径。 |
| 手动和实时校对 | 手动检查重新核对选词与 UTF-16 选区。实时快捷键当前只在唯一活动建议可解析时路由，列表多候选用对应行的按钮。当前提交把 Tab 交回宿主，设置页中「卡片显示 Tab 时应用」的提示仍在。该不一致留待原实现组的多建议与 TextEdit 增量。 |
| 权限、组词、焦点和陈旧建议 | 源码检查覆盖辅助功能权限、安全输入、敏感字段和应用筛选。键盘路由与实际写回各自复核窗口、字段、选区、文本与操作代次。普通写回在宿主无法提供足够的已提交输入状态时停下。真实输入法若报告零标记但仍显示候选，普通写回是否能观测到该状态仍需实测。校对的组合状态路径另查中文候选窗口。 |
| 重复写入与撤销 | 重复按键过滤、跨入口单写入占用和快照回读覆盖一次派发。普通结果路径发宿主原生 Paste，离屏 AppKit 插入和替换 2/2 可撤销。实时原生校对的已核验撤销走自己的快照及逆向编辑，实际宿主的 Cmd+Z 行为仍需测量。 |

离屏 WKWebView 的写回 6/6 各产生一次输入事件，保留预期文字与两侧格式，表单提交 0 次。无窗口挂载时，富文本探针的 `undoManager` 缺失，DOM Undo 返回 false，实际文字维持修改后。把同一视图挂到从未显示、未取得键盘焦点的窗口后，DOM Undo 和原生 `UndoManager.undo()` 各自恢复了原文及富文本标签。这个差异说明 detached WebKit 夹具的 false 对该夹具确实意味着无法撤销，Safari 中经产品 AX 菜单执行的 Paste 和 Cmd+Z 仍需实测。无头 Chromium 合成页面的写入及撤销 6/6，表单提交 0 次。 [面板测试](../../build/refine-shortcuts-stage-20261219/evidence/result-preview.retry.log) · [AppKit 和 WebKit](../../build/refine-shortcuts-stage-20261219/evidence/native-host.retry.log) · [未挂载 Undo](../../build/refine-shortcuts-stage-20261219/evidence/webkit-undo-detached.final.log) · [隐藏窗口 DOM Undo](../../build/refine-shortcuts-stage-20261219/evidence/webkit-undo-hidden.final.log) · [隐藏窗口原生 Undo](../../build/refine-shortcuts-stage-20261219/evidence/webkit-undo-native.log) · [Chromium](../../build/refine-shortcuts-stage-20261219/evidence/chromium.retry.log)

## 回归、模型和成品

- 完整源码回归 13 套、1,334/1,334，含 49 项状态、298 项行内、193 项写回及 44 项校对测试。44 项中有 12 项显式使用真实模型。前一版本的行内 347 项是其自身分母，快捷键提交已修改这组测试。 [回归原始日志](../../build/refine-shortcuts-stage-20261219/evidence/regressions.retry.log) · [计数和历史证据复校](../../build/refine-shortcuts-stage-20261219/evidence/summary.json)
- 真实模型以禁出网方式冷导入两次、重新启动复用六次，覆盖常规路径和 macOS `/tmp` 别名。空缓存显示缺失，禁网需求得到明确失败，本地导入后进入可用并完成 Core ML 校对。复用保留模型文件的原 inode 和元数据。独立 TAR 全量校验 20 个归档文件，并与签名 App 内索引一致。只允许本机环回的传输套件 37/37，包含两版真实 DMG 导入、恢复分段下载及零模型载荷复用。 [禁网状态与复用](../../build/refine-shortcuts-stage-20261219/evidence/model-lifecycle.log) · [独立归档](../../build/refine-shortcuts-stage-20261219/evidence/model-archive.log) · [传输套件](../../build/refine-shortcuts-stage-20261219/evidence/model-transfer.log)
- 预览默认关闭、旧设置迁移和双语入口通过 31/31，其中 22 项核对签名资源中的英中快捷键标签。简中结果按钮使用已有译法「替换选区」。隔离签名副本默认关闭时有 0 个模型文件，显式启用时预置 16 个。签名成品的两个不完整更新入口均在进入 AppKit 前拒绝。 [设置与双语](../../build/refine-shortcuts-stage-20261219/evidence/current-preview.retry.log) · [默认关闭](../../build/refine-shortcuts-stage-20261219/preview-tools/runs/signed-default-off/offline-seed.json) · [显式启用](../../build/refine-shortcuts-stage-20261219/preview-tools/runs/signed-enabled/offline-seed.json) · [更新入口](../../build/refine-shortcuts-stage-20261219/evidence/startup-entry.log)
- 项目原构建和打包脚本的 Apple Development 签名两次均成功。App 与 DMG 严格验签通过，两者的签名叶证书与两版真实旧 App 一致。DMG 内外 App 包树一致，均不含模型，安装链接有效。Gatekeeper 均返回 3，均无装订公证票据。 [成品检查](../../build/refine-shortcuts-stage-20261219/evidence/candidate.json) · [证书比对](../../build/refine-shortcuts-stage-20261219/evidence/public-leaf-parity.json)

| 签名成品 | 指纹 |
| --- | --- |
| [NotesCopilot.app](../../build/refine-shortcuts-stage-20261219/NotesCopilot.app) | 2.17.0（31），arm64，`local.notescopilot.app`，CDHash `bae99ec37ec28043e78e70b30b78d818bc8cbd87` |
| App 主程序 SHA-256 | `7ab998799f8b5979fe9eaa562e0036b1e315dacd5d53abc3d583636eb92aedc9` |
| App 包树 SHA-256 | `fb211b27a59f824dc010b9c59613b6fb69e7556828a2061bcb887580665d6a36` |
| [DMG](../../build/refine-shortcuts-stage-20261219/NotesCopilot-2.17.0-arm64.dmg) SHA-256 | `e519edbcb7c6ca7768dddef857d67d94a6c843c5583e427fc547db3784f5d9d6` |
| [源码归档](../../build/refine-shortcuts-stage-20261219/source.tar) SHA-256 | `42a211fbb08e5580894c089da847e4162f5eeca8ac8a0198cf0fd779c76cf2e2` |
| [桌面验收绑定](../../build/refine-shortcuts-stage-20261219/binding.json) | `80ca008959c5c2fcb257af13ccf43818d6864a5c82bbfcbbbe3508f29d2d68f0` |

保留了原 `3abe633` 的签名 App、DMG 和源码归档。三件指纹复校一致，历史证据 42/42，两版旧 DMG 的 SHA-256 均复校一致。实际桌面样本为 0。真实旧 App 菜单发起升级、物理键盘与输入法、Notes/TextEdit/Safari/Chrome/Orca 的真实写回与撤销、受保护目标实测和时延仍待桌面验收。本轮运行限于后台与离屏夹具，既有 App、个人资料、系统授权及发布状态保持原状。 [历史复校](../../build/refine-shortcuts-stage-20261219/evidence/summary.json) · [桌面计量自检](../../build/refine-shortcuts-stage-20261219/evidence/desktop-binding-selftest.log) · [阶段证据校验](../../build/refine-shortcuts-stage-20261219/SHA256SUMS)
