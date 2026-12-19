# 全局输入和行内校对验收

基线为 `02c0799184cd197e3eeac56a72b92b407299c258`。派发时工作区 HEAD、`origin/main` 和远端 `v2.16.3` 注释标签解引用一致。Orca 的 setup 状态为 `failed`，派发记录没有给出失败细节。已用 `git archive` 在本工作区构建独立的基线应用。源码构建使用现有 Xcode 命令行工具，快检实际推理另需经校验的本地模型资源。

## 功能边界

- 开关默认关。旧版未持久化 `nc.proofread.hosts` 的用户在开启后使用全局范围。持久化的列表即使为空或刚好等于旧内置列表，也保留为指定应用。显式切换范围写 `nc.proofread.scope`。选区工具共用的暂停、排除和仅允许名单优先。
- 实时捕获先核实前台 PID、窗口、焦点及其祖先、可编辑性、系统安全输入和 AX 保护标记。密码、敏感标记、各宿主公开的搜索字段和工具栏被排除。浏览器只观察 Web 正文中的可编辑字段，内部页面也排除。宿主必须用角色、受保护属性或标识提供足够的敏感元数据。业务应用内未标注的敏感正文应使用应用级隐私名单。
- AX 焦点、选区、正文、布局通知与 280 毫秒补读共同工作。短字段读取完整正文，范围读取不可用时可尝试带属性的范围，最后才对已知大小的小字段读取 `AXValue`。长度上限为 2,048 个 UTF-16 单元，较长字段只观察选区附近最多 800 个 UTF-16 单元。看不到的远端变更、未知长度或缺少正文权限会降级。已稳定的编辑按实际 UTF-16 变化记录，未完成的相邻请求合并，彼此不相交的变更只检查相应段落。当前一次最多检查四个受影响的句子。
- 输入法必须有可核实的空标记范围才能作为正文采样。可用字符范围或文本标记范围，Apple 中文候选窗另作阻断信号。普通键盘布局遇到明确的属性不支持或无值可直接读取本身已提交的 AX 正文。旧版的拼音启发式不能区分所有预编辑汉字，本实现遇到隐匿标记状态的 IME 会暂停。某些拼音、五笔、第三方输入法和宿主组合因此可能无法自动校对。切回普通键盘布局或有可验证标记状态的编辑器可继续。
- 写回要求当前文档、窗口、字段、完整正文版本、折叠光标、目标原文及样式匹配。跨段或混合样式不写，浏览器还需原生粘贴可用和可比较的文档身份。只派发一次写回，读回包含完整正文、目标样式和光标。每项应用后可撤销，最多保留五条连续且快照匹配的本地撤销记录。用户另行输入或切换字段时记录失效。长字段、无可靠光标或无法保真时保留复制修正句。
- 只有已核验的原生 TextEdit 路径、普通键盘布局、事件 Tap 可用并明确显示 Tab 时才尝试按键写回。只在确实发送改正文命令时消费该次按键，失败且没有发送改正文时放行原事件。浏览器通过点击应用，Tab 保留原生行为。图形标记在滚动或布局变化时退场，然后按最新视口重算。
- 受保护或组词状态不出卡。正文不可读时，已定位的普通编辑器可以提供手动选区校对入口。手动路径须重新核实来源和选区，最多取 160 个字符。无法核实正文时不会显示已校对结果。

## 集成接口

状态组可订阅 `LiveProofreadController.$inputEvent`。`ProofreadInputEvent.committed(utf16Length:)` 只表示观察到稳定的已上屏正文变化，参数是事件涉及的 UTF-16 长度，删除事件可为零。它无需模型成功或出现建议，同长度的不同编辑仍各自发布。`.paused(ProofreadInputPause)` 给出可消费的原因，如权限、隐私、范围、焦点、组词、正文、定位或内存。连续相同的暂停原因合并。`nil` 表示新字段建立或当前尚无事件。现有 `status`、模型调用方式、反馈库和显式写回 API 保留。诊断追踪中的 `input-pause` 和 `input-commit` 只包含枚举值或计数。

输入组调整了 `LiveProofread.swift` 里的捕获和行内展示。状态组如果也改动该入口，保留双方的发布事件和写回校验。`ProofreadInputPolicy.swift` 及 `ProofreadPreferences.swift` 分别提供策略和兼容的设置读取。编译 `src/Proofread*.swift` 的目标自动纳入新文件。独立只编译 `ProofreadInline.swift` 的测试目标须把 `ProofreadInputPolicy.swift` 纳入源列表。

## 已执行和待验收

| 项目 | 本组验证 | 协调端验收 |
| --- | --- | --- |
| 全局或指定范围、迁移、隐私名单、暂停 | 合成 `UserDefaults` 回归 | 用隔离配置检查中英文设置 |
| AX 策略、无按键改值、连续改值、选区替换、边界、去重 | 纯 Swift 合成回归 | 用 AppKit 和网页夹具跑跨进程 AX |
| 拼音、五笔及第三方输入法 | 模拟正标记、零长标记、候选窗和不公开标记状态。AppKit 夹具使用真实 `NSTextInputClient` 标记方法，已通过编译 | 在实际当前输入源和宿主核对。测试组词等待、取消、提交、中英混输、长停顿、连续提交和原生 Tab |
| 备忘录、TextEdit | 宿主已安装。此次仅构建与逻辑回归，旧版实机结论保留在旧工作区 | TextEdit 富文本点击与 Tab、逐次撤销、正文切换。Notes 另验有授权时的笔记身份，以及无自动化授权的复制路径 |
| Chrome、Safari | Chrome headless 只检查网页夹具脚本，Safari 仅确认存在 | 两个浏览器分别核对 `input`、`textarea`、富文本、原生 Tab、地址栏、同地址重载、滚动、关闭或切换窗口 |
| Orca、微信 | 宿主已安装，此次没有读取真实草稿或打开会话 | 用隔离 Orca 测试草稿和微信测试对话。勿发送内容。核对自绘编辑器能暴露的 AX 能力 |
| 飞书 | 常见应用路径未找到 Lark、Feishu 或飞书 | 已授权的测试账号和宿主可用后复验 |
| 模型、生产应用权限、听写和实际文本扩展 | 使用已安装应用的只读模型目录跑过本机推理。当前 CLI 的 Accessibility 和 Input Monitoring 预检为 true | 给隔离候选应用和测试 runner 确认 Accessibility。TextEdit Tab 验证须注意 Input Monitoring，Notes 写回需要 Notes Automation。候选应用内模型、系统听写和实际扩展驱动须单独跑 |

## 可复现步骤

```sh
scripts/run-tests.sh proofread-inline-tests selai-tests writeback-tests
NC_PROOFREAD_PACK=/Applications/NotesCopilot.app/Contents/Resources/ProofreadModel scripts/run-tests.sh proofread-tests
NC_BUILD_OUTPUT=build/refine-global-fields/verified.app NC_CODESIGN_IDENTITY=- ./build.sh
codesign --verify --strict build/refine-global-fields/verified.app
plutil -lint resources/zh-Hans.lproj/Localizable.strings
```

工作区隔离源码快照构建成功，产物 `build/refine-global-fields/verified.app` 通过 ad-hoc 签名校验。测试 runner 与原生夹具均通过 Swift 类型检查。逻辑回归通过 345 项行内校对、125 项选区与范围、177 项写回检查。通过 29 项模型套件检查，包括 MacBERT 实际推断、保留正确搭配、过期请求取消和错误摘要拒绝。Chrome headless 夹具自检返回 `data-selftest="pass"`。简体中文资源通过 `plutil -lint`。

`tests/fixtures/live-proofreading.html` 可直接用 `file://` 在独立浏览器打开。聚焦普通字段后输入合成句子「我以经完成。」「请确认审批留成。」，或分别使用静默追加、同长度替换、多行提交、连续两次变更、恢复上次正文。网页显示焦点、实际 `input` 次数和组词事件。静默追加不触发 DOM `input`，可检验补读。测试滚动、布局变化、失焦和应用切换时，先把鼠标停在原红线位置，再核对其消失和正确定位。密码、搜索、只读及浏览器地址栏用于负向测试。可用 `?selftest` 在 Chrome headless 验证夹具内部逻辑，检查输出 DOM 的 `body[data-selftest=pass]`。不把 headless 结果计为真实跨进程 AX 或可视验证。

协调端独占前台时运行 `NC_TEST_INPUT_FIELDS=1 scripts/check-startup.sh`。它会构建独立 AppKit/WKWebView 夹具，附加原生标记汉字、撤销组词后的无按键多行提交和安全字段测试。`NC_REQUEST_TEST_ACCESSIBILITY=1` 只在明确需要跑系统授权提示时启用。先用无交互的编译检查，避免争抢桌面。测试只使用合成正文，浏览器本地页面无需访问网络。
