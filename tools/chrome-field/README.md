# NotesCopilot Chrome 网页字段适配

Chrome MV3 扩展将 NotesCopilot 桌面本地校对面板接到获准的顶层网页 `<input type="text">` 和 `<textarea>`。Chrome 按需启动 NotesCopilot 可执行文件中的 AppKit 面板，使用已安装的离线 Core ML 模型生成中文修正稿。用户可在原生面板预览、编辑并确认写回。Control–Shift–Y 运行离线校对。网页路径不支持通用 AI 写作、Chat 或追问结果。

## 用户操作

1. 用 Chrome 的工具栏图标启用当前文档。
2. 聚焦普通输入框，按 Control–Shift–E 启用此字段。再次按同一组合键可关闭。再次点击工具栏图标可撤销当前文档的授权。
3. 在一句短文本内放置光标，或选中至多 640 个 UTF-16 单元，按 Control–Shift–Y 打开桌面本地校对面板。
4. 面板显示结果、原文和操作提示。预览中按 **I** 在原光标处插入，或追加到原选区末尾。已有选区时也可按 **A** 追加、**R** 替换原选区。按钮支持同样的写入操作。编辑结果时可按 Esc 回到预览，再用字母命令确认。
5. Chrome 回到原字段，验证实际值和最终光标，并给出状态提示。成功写入可用一次 Chrome 原生撤销恢复。

网页校对仍可单独使用。只有鼠标主动移动到稳定布局中的字段、且建议可见时，光标状态下的 Tab 才会应用当前建议。滚动、缩放、字段重排或失焦会清除这次悬停。网页 Control–Shift–I、Control–Shift–R 仍可写入**网页校对**生成的修正稿。桌面面板内的 Tab 保留 AppKit 导航。已有桌面实时校对授权和可验证的辅助功能访问时，未安装扩展或未启用的普通 Chrome 字段沿用桌面检查、状态与建议。扩展只对当前获准字段取得本地租约，桌面撤下该字段的提示后，扩展才开始校对和接受写入。打开桌面本地校对面板时会清除网页上已有的建议。已观察到的明确关闭会保留在桌面进程的原文档与字段身份中。切换到其他字段、页面或浏览器实例不会携带旧的结果。

## 用户侧最小设置

- 准备此源码构建的 NotesCopilot app 和独立取得、已安装的校对模型包。app 本身不包含模型。
- 在 Chrome 159 或更新版本的专用数据目录打开 `chrome://extensions`，启用开发者模式并加载 `tools/chrome-field/extension`，记录扩展 ID。若使用普通 Google Chrome macOS 应用，可用 `open -na "Google Chrome" --args --user-data-dir=/absolute/path/to/dedicated-profile` 单独启动该配置。
- 在专用数据目录创建 `NativeMessagingHosts/com.notescopilot.chrome_field.json`。清单的 `name` 是 `com.notescopilot.chrome_field`，`type` 是 `stdio`，`description` 可写 NotesCopilot Chrome fields，`allowed_origins` 仅包含 `chrome-extension://<id>/`。将 `path` 指向当前用户所有的本机可执行启动脚本。启动脚本把下方占位符替换成绝对路径和该扩展 origin，并保留原样转交 Chrome 提供的参数。

```sh
#!/bin/sh
exec '/absolute/path/NotesCopilot.app/Contents/MacOS/NotesCopilot' \
  --chrome-field-host 'chrome-extension://<id>/' --installed-model "$@"
```

本地开发可把 `--installed-model` 换成隔离模型包的绝对路径。常规部署仍需要提供受信的扩展分发与 host 注册方式。Chrome 企业策略、未满足最低版本、缺少模型及扩展 origin 不匹配均可能阻止使用。测试经由专用配置完成。源码交付未发布扩展或安装 host。前台 Chrome 与 macOS 的焦点交接需在允许使用实际前台窗口的环境中验收。

## 通信与写入边界

扩展仅申请 `activeTab`、`scripting` 和 `nativeMessaging`。没有主机权限、静态内容脚本、iframe 注入或网络连接权限。只有当前文档和字段的两次明确授权以及可信的页面快捷键能创建桌面会话。桌面会话使用单独的 Chrome Native Messaging 连接，Chrome 直接启动同一个 NotesCopilot 可执行文件的辅助进程。进程有自己的原生面板，只有当前连接的标准输入输出。Chrome 传入的 origin 必须与启动脚本中的固定 origin 一致。正常运行要求原 Chrome 进程是这个辅助进程的父进程，并在接管前处于前台。模型加载走本地清单校验，不触发模型交付，不读取个人反馈或调用远程 AI。

跨进程租约只记录随机会话 ID、单调时钟期限和显式撤销状态。锁以 Chrome 进程和启动时间分隔，存于用户的 NotesCopilot 应用支持目录。崩溃时内核释放锁，桌面等已发放的渲染器许可失效后才接手。用户暂停和应用隐私名单仍生效。当前选区或光标所在短句只在开始时送出。字段完整值、选区方向、版本和文档标识留在浏览器内。面板接管、提交准备、返回和最终提交都使用同一个限时请求 ID。窗口、标签或文档变化、授权关闭、活动字段变化、字段内容或选区变化、组词及保护属性变化都可使请求失效。预期的 Chrome → 原生面板 → 同一 Chrome 进程返回由会话阶段授权。真实切出原生面板会终止会话。网页再次检查浏览器焦点、原文、原范围和目标长度后，消费唯一一次提交并同步调用浏览器原生编辑。宿主收到的是验收状态，无字段回读文本。

写回使用 Chromium 的 `document.execCommand('insertText')`，用同一控件的选区移动隔开相邻的键入撤销分组。页面的既有按键处理优先。编辑前向字段发送可取消的非可信 `beforeinput`，由页面选择是否接受。确认需要一次可信的浏览器编辑，再短时观察原控件的结果和光标。同步和微任务回填会弃用写入并保留当次 Tab 导航。页面随后在计时器中回填时，原按键的默认动作已经决定，扩展会恢复仍属于本次操作的选区、显示回填状态、停用原控件的自动写回，下一次 Tab 继续原生导航。观察期内的主动键入、点击或换焦结束核实并保留新操作。通过只表示在观察期内核对成功。Chrome 的脚本编辑接口无法生成可信 `beforeinput`，仅接受可信事件或自行重置编辑历史的控件需使用网站自身编辑方式。原生编辑和撤销分组需要随 Chrome 升级复验。Chrome 地址栏、iframe、影子 DOM、自定义富文本编辑器、密码表单、只读及敏感字段不适用。

## 证据与复验

旧 `legacy` 路径保留独立的 17 项真实 Chrome 检查。`wire` 向 Chrome 直接发送固定夹具载荷，验证回读、撤销及边界拒绝。`simulated` 以确定性函数替代推理。`real` 通过 Native Messaging 运行同一 AppKit 面板、真实离线模型和网页执行器，以隔离夹具提供操作意图与焦点结果。后两条路径的面板均离屏，使用真实结果路由和 Chrome 的原生输入、撤销事件。测试报告分别记录应用和 Chrome 对象以及退出回执。

```sh
bash tests/chrome-field/build-fixture.sh /absolute/path/to/evidence/ChromeFixture.app

node tests/chrome-field/run.mjs /path/to/chrome /path/to/NotesCopilot \
  /path/to/local-model /absolute/path/to/evidence legacy

node tests/chrome-field/run.mjs /path/to/chrome \
  /absolute/path/to/evidence/ChromeFixture.app/Contents/MacOS/NotesCopilot \
  /path/to/local-model /absolute/path/to/evidence real
```

将最后参数换成 `simulated` 可复验推理替身路径。将其换成 `wire` 并使用正常 app 可复验协议夹具。
