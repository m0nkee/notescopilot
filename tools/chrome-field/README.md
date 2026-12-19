# NotesCopilot Chrome 网页字段适配

Chrome MV3 扩展在普通网页的顶层 `<input type="text">` 和 `<textarea>` 内执行原生编辑。`ProofreadEngine.swift` 现有的 `LocalProofreader` 生成中文校对建议和对应修正稿。原应用和网页间通过 Chrome Native Messaging 的标准输入输出通信，只向本机进程传当前用户启用的短句或单行选区。

## 用户操作

1. 在需要校对的普通网页点击扩展工具栏按钮，授权当前文档。再次点击可关闭。
2. 在拟编辑字段内按 Control–Shift–E，明确开启此字段。一个文档一次只启用一个字段。再次在该字段按同样快捷键可关闭。
3. 将光标移到待校对句子，或选中一段单行文字。悬停字段可看到找到的修改和可用按键。

| 操作 | 网页内快捷键 | 条件 |
| --- | --- | --- |
| 插入修正稿 | Control–Shift–I | 已有修正稿时，在光标处插入，或在所选原文末尾追加。 |
| 用修正稿替换 | Control–Shift–R | 已有修正稿且原选区仍存在时，替换该选区。 |
| 应用一条校对建议 | Tab | 字段仍有焦点、选区为光标、鼠标悬停字段且建议可见时，替换建议对应的原文。 |
| 撤销 | Chrome 原生撤销 | Chrome 原生编辑历史保存每次成功操作。 |

Chrome 的普通 Tab 导航适用于没有当前可见建议、已有选区、正在组词或使用修饰键的情况。应用后的建议立即失效。继续输入或明确更改字段选区会重新分析。

## 隔离接入

- 扩展入口为 `tools/chrome-field/extension/manifest.json`。目前最低 Chrome 主版本为 159。它申请 `activeTab`、`scripting` 和 `nativeMessaging`，通过显式工具栏动作拿到当前文档的临时授权。无主机权限、静态内容脚本或网络连接能力，无 iframe 注入。选中的字段仍需第二次显式授权。
- `src/main.swift` 在创建 AppKit 应用前调用 `ChromeFieldNativeHost.runIfRequested`。Native Messaging host 名为 `com.notescopilot.chrome_field`。用 Chrome 专用数据目录时，注册文件放在该目录内的 `NativeMessagingHosts/com.notescopilot.chrome_field.json`。`type` 为 `stdio`，`allowed_origins` 仅允许获准扩展的 ID，`path` 指向可执行启动脚本的绝对路径。
- Chrome 把调用扩展的 origin 作为启动脚本的第一个参数。启动脚本以 `exec` 调用构建好的 `NotesCopilot --chrome-field-host <固定的扩展 origin> --installed-model "$@"`，其中 `<固定的扩展 origin>` 包含末尾 `/`。本地验证可将 `--installed-model` 换成已准备的模型包绝对路径。host 检查传入 origin 与固定 origin 一致，以随构建发布的模型目录索引校验模型清单及文件。未准备好模型时无候选。运行校对无需启动桌面应用、新增 macOS 权限或联网下载。
- `field.js` 管理用户授权、当前字段、文档、可见性、焦点、选区、版本和原文。结果与请求绑定，在最终 `insertText` 调用前再次核对范围和原文。写入是同一页面任务内的同步浏览器编辑调用。`insertText` 属于 Chrome 保留的旧式编辑 API，能够进入该控件的撤销栈。同一控件的选择区间暂时移动并复原，将这次编辑和相邻打字划为不同撤销步骤。Chrome 升级时须复验这一行为。
- 敏感字段按控件类型、自动填充属性、可编辑性、标签和部分表单上下文筛除。网页可自行命名字段，显式逐字段授权仍是必要边界。host 使用白名单中文修改、本地模型和默认置信度，不加载个人反馈、词库或离线审阅。
- 此提交的 I/R 输入是从获准浏览器字段生成的本地修正稿。桌面 AI 结果接入时可在 `SelectionAI.swift` 的 `writeResult(_:isEventValid:)` 与 `Chat.swift` 的 `performResultKey(_:isEventValid:)` 读取稿件和结果版本，为该结果增加浏览器侧先行建立的请求和版本绑定，再走 `field.js` 的同一同步执行路径。桌面结果面板快捷键和生成稿件协议留待接入，现有快捷键树可单独合入此提交。

Chrome 公开接口参考 [activeTab](https://developer.chrome.com/docs/extensions/develop/concepts/activeTab)、[Chrome Native Messaging](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging)、[Chromium 数据目录解析](https://chromium.googlesource.com/chromium/src/+/refs/heads/main/chrome/common/chrome_paths.cc) 和 [Chromium 原生撤销记录中的 insertText](https://issues.chromium.org/issues/40626763)。

## 复验

构建隔离的 NotesCopilot app，再运行夹具。参数分别是 Chrome 可执行文件、构建产物中的 NotesCopilot 可执行文件、已取得的校对模型包目录和现有证据目录。测试脚本新建 Chrome 数据目录，在该目录注册 host，用开发者协议启动工具栏动作和键盘。模拟页面由回环服务器提供，编辑由扩展执行。每次测试保留浏览器目录、测试证据、模型阶段日志和测试对象的退出记录。

```sh
node tests/chrome-field/run.mjs \
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' \
  build/NotesCopilot.app/Contents/MacOS/NotesCopilot \
  /absolute/path/to/ProofreadModel \
  /absolute/path/to/evidence-directory
```
