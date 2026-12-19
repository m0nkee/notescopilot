# 2.17.0 写回快捷键验收

冻结集成基线为 `3abe633232f64ab3616000ebbc53fa3d6a9e6df8`。本轮在快捷键工作树保留 `b675e2432f28b3b41fd5e110132c61fdb88bb975` 并追加修复。验证期间 Apple Silicon Mac 运行 macOS 26.5.2（25F84），锁屏状态由 `CGSSessionScreenIsLocked=Yes` 确认。

| 当前焦点 | 插入 | 替换 |
| --- | --- | --- |
| 结果面板命令态 | `I`，`A` 兼容原来的追加 | `R` |
| 编辑结果、填写追问、原输入框保持焦点 | `⌃⇧⌘I` | `⌃⇧⌘R` |
| 实时校对，原编辑器保持焦点 | `⌃⇧⌘I`，在原光标处插入已选建议文字 | `⌃⇧⌘R`，替换该条建议标记的文字 |

在原编辑器按 `⌃⇧⌘P` 打开实时建议。只有一条时可直接写回。有多条时用主键区的 `⌃⇧⌘1`、`⌃⇧⌘2` 或 `⌃⇧⌘3` 选择对应行。该行显示「已选」及可用的插入、替换键位。多条建议未选定时，两种写回键均不会选用首条。焦点、文本版本、选区或候选列表变化会使旧选择失效。普通方向键和宿主 Tab 不用于选择建议。组词中、无法确认上屏状态或快捷键目标时，按键交给宿主。

插入在原光标处，有选区时保留原文并在选区末尾插入。替换只作用于原选区或核实的建议锚点。只有光标时，面板会提示先选中文字再打开工具。编辑和追问使用最新确认的稿件。原文、差异、未完成的输出、无绑定的服务选区和无法校验的字段可复制已有文本。

适用入口包括双按 M、划词、自定义起草、翻译、润色、改写、追问、主 AI 面板、产出确认稿的斜杠命令、手动校对及单条实时校对。模板、关键词扩展和原生格式命令仍按其直接执行语义工作。普通工具可在实时校对关闭时使用。Notes 在写回时核对笔记身份，其他应用按全局范围及隐私设置和字段能力开放。实现针对普通 AppKit 编辑器、Chrome 和 Safari 的可编辑地址栏和网页输入框以及 Orca 等 Electron 编辑器。校对仍跳过地址栏及搜索字段。

权限不足、受保护或被排除的字段、只读内容、多个选区、只能读取文本标记的宿主、无法确认输入法状态或不提供原生粘贴的自定义控件均可能只能复制。单行字段拒绝多行稿件。写回调用一次宿主原生 Paste、Notes 保留样式粘贴或实时校对原生替换。实时校对替换使用校对卡片撤销，插入使用宿主撤销。无法核对写入结果时提示检查原字段。自定义网页和聊天编辑器需用其实际界面验收。

## TextEdit 与浏览器兼容性

`v2.16.3` 的仓库报告记录了文本编辑在样式一致的可编辑文本上悬停 Tab 替换及撤销，以及 Chrome、Safari 的原生 Tab 焦点切换。`3abe633` 保留该分流，并要求当前输入源是键盘布局。`b675e24` 移除了悬停 Tab 分支。本次恢复限时的原生路径和回归测试，重用已核验替换后的撤销流程。

只有文本编辑中指针仍在同一条有效建议或其悬停卡内、写回资格和选区仍可核验、未组词且卡片显示 Tab 时，普通 Tab 才用于替换。限时读回要求目标选区、全文片段、样式和原编辑器身份都吻合，才发送一次原生替换。Chrome、Safari 和其他网页字段保留 Tab。新增组合键可独立用于已选建议，包括文本编辑。

行内套件由 `3abe633` 的 347 项降到 `b675e24` 的 298 项，移除的是原生 Tab 路由、延迟 AX 读回复核、无写入时的选择恢复和同一夹具的替换后精确撤销。相关用例已恢复，并加测显式选行后的失效和新卡片的独立确认。

原字段和结果面板的写回快捷键都检查中文候选窗，实际写入前还会复核。即使宿主报告零长度标记，候选窗可见或候选窗状态未知时仍会放行快捷键并停止写入。合成回归在剪贴板准备后、派发前把候选状态从已确认关闭切换为可见，核对派发为零且命名剪贴板恢复。真实输入法窗口仍在桌面验收范围。

## WKWebView 撤销对照

在同一个 `WKWebView` 的 `input`、`textarea` 和 `contenteditable` 上各做插入和替换。原生对照直接使用 AppKit 的选区读入入口，以命名剪贴板粘贴。应用路径运行产品的 `InputFieldBridge.pasteText` 剪贴板事务和写入读回，再通过注入的同一原生入口派发。每次核对单次派发、一次输入事件、UTF-16 文本、两侧样式和零表单提交。应用路径还核对命名剪贴板恢复。

| 同一视图的状态 | 直接原生粘贴 | 应用粘贴事务 |
| --- | --- | --- |
| 脱离窗口 | 6/6 写回，`undoManager=nil`，0/6 撤销 | 6/6 写回，0/6 撤销 |
| 挂到从未显示的窗口，设为该窗口内部第一响应者 | 6/6 写回，6/6 原生 Undo 精确恢复 | 6/6 写回，6/6 原生 Undo 精确恢复 |

原报告的离屏 DOM `execCommand('undo')` 在六项中仍返回 `false`。直接原生粘贴复现了脱离窗口时同样的撤销限制。挂到隐藏窗口后，两条路径均通过，能解释该夹具中的 `false`。应用事务使用命名剪贴板，AX 菜单按压、系统剪贴板和物理键盘留给桌面验收。WebKit 的 macOS 实现将编辑撤销注册到视图的 UndoManager。[WebKit 源码](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/mac/WebViewImpl.mm#L3051)

## 锁屏验证

| 证据 | 结果 |
| --- | --- |
| AppKit 离屏文本视图 | 用命名剪贴板执行插入和替换。两项都核对了 UTF-16 文本、左右富文本样式和 Undo 后的完整富文本。 |
| 离屏 WKWebView | 原始 DOM 写回 6/6。上述直接原生粘贴和应用事务的 24 项对照全部符合预期。 |
| 无头 Chromium | 同一 DOM 夹具六项通过，Undo 恢复原文，表单提交数为零。夹具中的单行输入框模拟地址栏文本，浏览器顶栏需实机验证。 |
| 应用层 | 离屏结果面板 63/63，覆盖 `I/R/A`、原稿与手改稿、连续追问和原目标绑定。行内 356/356，覆盖显式选行和失效、普通 Tab 放行和 TextEdit 的限时替换与精确撤销序列。写回 204/204，覆盖快捷键解码、普通方向键放行、中文候选窗和剪贴板归属。隔离 ad hoc 构建和严格签名校验通过。 |

AppKit、WebKit 和 Chromium 的结果来自夹具。TextEdit 的兼容结论来自历史实机报告、代码对照和本轮合成回归。当前候选的真实宿主结果仍待签名后验收。

```sh
mkdir -p build/writeback-review
NC_BUILD_OUTPUT="$PWD/build/writeback-review/final/NotesCopilot.app" NC_CODESIGN_IDENTITY=- bash build.sh
codesign --verify --deep --strict "$PWD/build/writeback-review/final/NotesCopilot.app"
bash scripts/run-tests.sh
NC_TEST_RESULT_PREVIEW_ONLY=1 NC_TEST_INPUT_FIELDS=0 NC_TEST_SYSTEM_SERVICE=0 bash scripts/check-startup.sh
bash scripts/run-tests.sh writeback-host-fixtures
profile=$(mktemp -d "$PWD/build/writeback-review/chromium.XXXXXX")
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --no-first-run \
  --no-default-browser-check --disable-background-networking --disable-component-update --disable-sync \
  --user-data-dir="$profile" --dump-dom \
  "file://$PWD/tests/fixtures/writeback-hosts.html" > build/writeback-review/chromium.html
rg 'data-passed="true"' build/writeback-review/chromium.html
```

## 桌面待验收

1. 在独立测试笔记和 TextEdit 文档中测试空光标、中文与 emoji 选区、两个相同短语、含列表或链接的富文本。用两种快捷键路径写回并撤销，核对格式、原文、落点和剪贴板。在 TextEdit 用 ABC 键盘布局悬停样式一致的单条建议，按 Tab，再用校对卡片撤销。核对文字、样式和光标完全恢复。
2. 分别在 Chrome 和 Safari 顶栏验证已输入的 URL 和未提交搜索词，保持实际页面 URL 和本地回环请求数不变。测试普通网页的 `input`、`textarea`、`contenteditable`、只读和密码字段。用 Orca 草稿及另一个 Electron 编辑器核对原消息未发送、空输入框占位符未写入、只读聊天记录仅可复制。
3. 分别用双 M、划词、主面板、产出确认稿的全局斜杠、手动校对和实时校对。实时列表分别用纯键盘选第二、第三条再执行插入与替换。检查未选行、编辑态、连续追问、跨窗口同名字段、焦点变化、结果切换和快速连按。关闭实时校对后复测普通写作工具。
4. 用物理键盘验证中英文界面按键提示。检查简体拼音、另一种输入法、Esc、Tab、粘贴、听写、文本扩展、切换应用和系统剪贴板更新。记录候选窗仍可见而 AX 标记范围为零时的真实行为、任何不可确认的写回，以及 Undo 是否恢复原文及样式。

## English

| Focus | Insert | Replace |
| --- | --- | --- |
| Result panel in command mode | `I`, with `A` kept as the append alias | `R` |
| Editing the result or a follow-up, or keeping focus in the original field | `Control–Shift–Command–I` | `Control–Shift–Command–R` |
| One active live proofreading suggestion | `Control–Shift–Command–I` inserts the selected suggestion’s proposed text at the original caret | `Control–Shift–Command–R` replaces that suggestion’s marked text |

Press `Control–Shift–Command–P` to open live suggestions and keep focus in the original editor. When there are two or three suggestions, hold `Control–Shift–Command` and press the corresponding number-row key. The row shows **Selected** and its available write shortcuts. Both write shortcuts wait for a choice in a multi-suggestion list. A focus, text version, selection or list change clears the choice. Ordinary arrow keys keep their host behavior. In TextEdit, plain Tab also replaces when a verified hover card advertises it and the input source is a keyboard layout. Browsers keep native Tab behavior.

Insert preserves the source and writes at the original caret or after the original selection. Replace uses the original selection or a specific, verified suggestion anchor. With only a caret, select the text and reopen the tool first. Pending generation, read-only previews, detached Services results and unverifiable fields leave writing unavailable.

With a built-in Chinese input source selected, ordinary writeback requires verified candidate-window absence, even with a zero-length marked range. The isolated regression changes the simulated candidate-window state after clipboard preparation and verifies zero dispatches and clipboard restoration.

The routes cover double M, selected text, drafting, translation, polishing, rewriting, follow-ups, the main AI panel, slash commands that produce reviewed text, manual proofreading and live suggestions. The intended host matrix includes Notes, TextEdit, browser address bars and web editors, and Electron composers such as Orca. Explicit browser address-bar writing is available when the field can be verified. Live proofreading continues to skip browser address and search fields. App privacy settings, password protection, editable AX ranges and a native Paste command determine availability. Single-line fields decline multiline results.

On the locked screen, the same WebKit controls passed six insert/replace cases through native paste and six through the app’s paste transaction with an injected native destination. In the detached view both routes lacked Undo. With the same view attached to a window that was never shown, both restored the text and formatting in all six cases. Physical key delivery, accessibility menu dispatch in actual hosts, browser address bars, native browser Undo, signed Notes and Electron writeback, input methods and application switching remain in the desktop acceptance matrix above.
