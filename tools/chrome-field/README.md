# NotesCopilot Chrome 网页字段适配

Chrome MV3 扩展将 NotesCopilot 的常规写作工具接到获准的顶层网页 `<input type="text">`、`<input type="search">` 和 `<textarea>`。常规写作复用原生写作菜单、已有模型设置、结果编辑和追问，不包含任何自动校对、实时监听或本地校对模型。

## 用户操作

1. 用 Chrome 的工具栏图标启用当前文档。
2. 聚焦普通输入框，按 `Control–Shift–E` 启用此字段。再次按同一组合键可关闭。再次点击工具栏图标可撤销当前文档的授权。
3. 按 `Control–Shift–U` 打开普通写作工具。选中文字后可使用校对、润色、翻译等快捷动作或填写自定义指令；只有光标时直接填写起草指令，空字段也可以起草。
4. 在原生面板预览、编辑或追问。预览中 **I** 在原光标处插入，已有选区时 **I** 和 **A** 追加到该选区末尾，**R** 替换原选区。无选区时只显示插入入口。编辑结果时可按 `Esc` 回到预览，再用字母命令确认。
5. Chrome 回到原字段，核验实际值、选区、焦点、输入法状态和最终光标，并给出状态提示。成功写入可用一次 Chrome 原生撤销（`⌘Z`）恢复。原生 `Tab` 键始终由浏览器保留。

## 用户侧最小设置

- 准备此源码构建的 NotesCopilot app，普通写作使用 NotesCopilot 设置中的现有模型配置。
- 在 Chrome 159 或更新版本的专用数据目录打开 `chrome://extensions`，启用开发者模式并加载 `tools/chrome-field/extension`，记录扩展 ID。
- 在专用数据目录创建 `NativeMessagingHosts/com.notescopilot.chrome_field.json`，清单的 `name` 是 `com.notescopilot.chrome_field`，`type` 是 `stdio`，`allowed_origins` 仅包含 `chrome-extension://<id>/`，`path` 指向本机可执行启动脚本：

```sh
#!/bin/sh
exec '/absolute/path/NotesCopilot.app/Contents/MacOS/NotesCopilot' \
  --chrome-field-host 'chrome-extension://<id>/' "$@"
```

## 通信与写入边界

扩展仅申请 `activeTab`、`scripting` 和 `nativeMessaging`，没有主机权限、静态内容脚本、iframe 注入或网络连接权限。启用字段后不自动读取正文、不定时检查、不绘制红线、不拦截 `Tab`。只有用户主动按 `Control–Shift–U` 时，才读取当前非空选区（或空光标）并打开原生写作面板。页面 URL、周边文本和完整字段值不会发送给模型服务。窗口、标签、导航、授权关闭、活动字段、正文、选区、中文拼音组词及保护属性变化都会使会话失效。写入使用 `document.execCommand('insertText')` 并短时核验，单步原生撤销有效。

## 隔离验证

```sh
bash tests/chrome-field/build-fixture.sh /absolute/path/to/evidence/ChromeFixture.app
node tests/chrome-field/run.mjs /path/to/chrome \
  /absolute/path/to/evidence/ChromeFixture.app/Contents/MacOS/NotesCopilot \
  /absolute/path/to/evidence
node --test tests/chrome-field/field-ime-staleness.test.mjs
```
