# 2.17.0 写回快捷键验收

开发基线为冻结提交 `3abe633232f64ab3616000ebbc53fa3d6a9e6df8`。本轮在 Apple Silicon、macOS 26.5.2 的隔离工作树构建和验证。实机验收留给签名后的集成候选。

| 当前焦点 | 插入 | 替换 |
| --- | --- | --- |
| 结果面板命令态 | `I`，`A` 兼容原来的追加 | `R` |
| 编辑结果、填写追问、原输入框保持焦点 | `⌃⇧⌘I` | `⌃⇧⌘R` |
| 单条实时校对建议 | `⌃⇧⌘I`，在原光标处插入该条建议文字 | `⌃⇧⌘R`，替换该条建议标记的文字 |

插入在原光标处，有选区时保留原文并在选区末尾插入。替换只作用于原选区或核实的建议锚点。只有光标时，面板会提示先选中文字再打开工具。编辑和追问使用最新确认的稿件。原文、差异、未完成的输出、无绑定的服务选区和无法校验的字段可复制已有文本。实时校对列表有多条建议时用对应行的按钮。Tab 交回宿主。

适用入口包括双按 M、划词、自定义起草、翻译、润色、改写、追问、主 AI 面板、产出确认稿的斜杠命令、手动校对及单条实时校对。模板、关键词扩展和原生格式命令仍按其直接执行语义工作。普通工具可在实时校对关闭时使用。Notes 在写回时核对笔记身份，其他应用按全局范围及隐私设置和字段能力开放。实现针对普通 AppKit 编辑器、Chrome 和 Safari 的可编辑地址栏和网页输入框以及 Orca 等 Electron 编辑器。校对仍跳过地址栏及搜索字段。

权限不足、受保护或被排除的字段、只读内容、多个选区、只能读取文本标记的宿主、无法确认输入法状态或不提供原生粘贴的自定义控件均可能只能复制。单行字段拒绝多行稿件。应用只执行一次原生 Paste 或 Notes 的保留样式粘贴。实时校对原生替换继续走校对撤销。无法核对写入结果时提示检查原字段。自定义网页和聊天编辑器可定义自己的粘贴行为，需用其实际界面验收。

## 锁屏验证

| 证据 | 结果 |
| --- | --- |
| AppKit 离屏文本视图 | 用独立剪贴板执行插入和替换。两项都核对了 UTF-16 文本、左右富文本样式和 Undo。 |
| 离屏 WKWebView | 三类控件各核对插入和替换，共六项通过。每项收到一个输入事件、保留两侧文字与富文本样式，表单提交数为零。离屏脚本的 Undo 调用返回 false。 |
| 无头 Chromium | 同一 DOM 夹具六项通过，Undo 恢复原文，表单提交数为零。夹具中的单行输入框模拟地址栏文本，浏览器顶栏需实机验证。 |
| 应用层 | 离屏结果面板 63 项通过。覆盖 `I/R/A`、原稿与手改稿、连续追问，以及绑定原范围。仓库逻辑检查还覆盖重复按键过滤、组词判断、剪贴板项目与变更归属。隔离 ad hoc 构建及严格签名校验通过。英文源文案和简体中文资源的 11 个键通过核对。 |

AppKit、WebKit 与 Chromium 夹具执行各自的原生文本视图 API 或 DOM 编辑命令。它们未投递应用全局键盘事件，也没有通过外部宿主执行 NotesCopilot 的 AX 写回。

```sh
mkdir -p build/writeback-review
NC_BUILD_OUTPUT="$PWD/build/writeback-review/NotesCopilot.app" NC_CODESIGN_IDENTITY=- bash build.sh
bash scripts/run-tests.sh
NC_TEST_RESULT_PREVIEW_ONLY=1 NC_TEST_INPUT_FIELDS=0 NC_TEST_SYSTEM_SERVICE=0 bash scripts/check-startup.sh
swiftc -parse-as-library tests/writeback-host-fixtures.swift -o build/writeback-review/host-fixtures
build/writeback-review/host-fixtures "$PWD/tests/fixtures/writeback-hosts.html"
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --no-first-run \
  --no-default-browser-check --disable-background-networking --disable-sync \
  --user-data-dir="$PWD/build/writeback-review/chrome-profile" --dump-dom \
  "file://$PWD/tests/fixtures/writeback-hosts.html" > build/writeback-review/chromium.html
rg 'data-passed="true"' build/writeback-review/chromium.html
```

## 桌面待验收

1. 在独立测试笔记和 TextEdit 文档中测试空光标、中文与 emoji 选区、两个相同短语、含列表或链接的富文本。用两种快捷键路径写回并撤销，核对格式、原文、落点和剪贴板。
2. 分别在 Chrome 和 Safari 顶栏验证已输入的 URL 和未提交搜索词，保持实际页面 URL 和本地回环请求数不变。测试普通网页的 `input`、`textarea`、`contenteditable`、只读和密码字段。用 Orca 草稿及另一个 Electron 编辑器核对原消息未发送、空输入框占位符未写入、只读聊天记录仅可复制。
3. 分别用双 M、划词、主面板、产出确认稿的全局斜杠、手动校对和实时校对。检查编辑态、连续追问、实时列表多候选、选择中的单条建议、跨窗口同名字段、焦点变化、结果切换和快速连按。关闭实时校对后复测普通写作工具。
4. 用物理键盘验证中英文界面按键提示。检查简体拼音、另一种输入法、Esc、Tab、粘贴、听写、文本扩展、切换应用和系统剪贴板更新。记录真实宿主的实际结果、任何不可确认的写回，以及 Undo 是否恢复原文及样式。

## English

| Focus | Insert | Replace |
| --- | --- | --- |
| Result panel in command mode | `I`, with `A` kept as the append alias | `R` |
| Editing the result or a follow-up, or keeping focus in the original field | `Control–Shift–Command–I` | `Control–Shift–Command–R` |
| One active live proofreading suggestion | `Control–Shift–Command–I` inserts that suggestion’s proposed text at the original caret | `Control–Shift–Command–R` replaces that suggestion’s marked text |

Insert preserves the source and writes at the original caret or after the original selection. Replace uses the original selection or a specific, verified suggestion anchor. With only a caret, select the text and reopen the tool first. Pending generation, read-only previews, detached Services results and unverifiable fields leave writing unavailable. Tab keeps its native behavior. A list with several live suggestions offers buttons per row.

The routes cover double M, selected text, drafting, translation, polishing, rewriting, follow-ups, the main AI panel, slash commands that produce reviewed text, manual proofreading and live suggestions. The intended host matrix includes Notes, TextEdit, browser address bars and web editors, and Electron composers such as Orca. Explicit browser address-bar writing is available when the field can be verified. Live proofreading continues to skip browser address and search fields. App privacy settings, password protection, editable AX ranges and a native Paste command determine availability. Single-line fields decline multiline results.

The locked-screen checks cover native AppKit editing and Undo, DOM editing in isolated WebKit and headless Chromium, and application logic. In the detached WebKit view, DOM writes passed but the Undo command returned false. Physical key delivery, the Safari and Chrome address bars, signed Notes and Electron writeback, native browser Undo, input methods and application switching belong to the desktop acceptance matrix above.
