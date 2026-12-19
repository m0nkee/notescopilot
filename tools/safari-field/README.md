# Safari 网页字段校对与写作

Safari 扩展的编译目标为 Apple Silicon 和 macOS 14，普通应用仍以 macOS 13 为最低版本。Safari 17.4 到 26.1 可走不依赖 Navigation API 的路径，旧版本实际装载仍需签名后的专用环境核查。Safari 工具栏授权当前 HTTP(S) 顶层页面。用户再授权所聚焦的普通单行文本输入框或 textarea，之后才读取该字段当前句子或用户选区。校对使用 App 已安装的本地模型，扩展包没有模型，原生扩展进程没有网络权能。普通写作从网页打开现有面板，用户主动选定写作工具或提交指令后，App 才根据其写作设置请求模型。

关闭应用、离开受支持的浏览器、文档切换或字段授权失效会使会话结束。Safari 已获得活跃写入租约时，桌面 AX 对该浏览器进程让出编辑权。只有当前 AX 窗口、网页和字段能与扩展授权的文档及 DOM 标识对应，状态才显示 Safari 扩展负责此字段。无法对应时显示交接等待。网页租约结束后，桌面仅在独立的 AX 授权、实时校对和应用范围允许时重新建立原文观察。扩展撤权不更改桌面偏好。浏览器端会再次检查原文、选区、焦点和权限，并用原生编辑命令提交。

## 构建

在仓库根目录指定一个尚不存在的输出目录。需要 macOS、Xcode、Safari Web Extension Packager 和 Python 3。

```sh
bash tools/safari-field/build-macos.sh /path/to/new-safari-output
```

默认产物为 ad hoc 签名，只用于核验编译、包结构、资源、权能和无模型打包。真正装载需要同一团队签名并授权的 App Group，以及匹配的包含应用与扩展身份。本机套接字两端校验对方正在运行的签名身份。构建脚本接受显式的 `NC_SAFARI_SIGNING_IDENTITY`、`NC_SAFARI_APP_GROUP`、`NC_SAFARI_BUNDLE_ID`，会嵌入扩展并签名。配置描述文件、App Group 注册和公证由签名团队处理。组容器内 `ncs-field.socket` 的完整路径须符合 Darwin 本地套接字路径上限。未满足授权或路径要求时，网页没有可用租约。

正式分发应按 Apple 的规则选择 Mac App Store，或采用合规的 Developer ID 签名和公证。安装并启用只适用于明确获准的测试环境。扩展的宿主是实际 NotesCopilot 应用和其内嵌 `.appex`。[Apple 原生消息](https://developer.apple.com/documentation/safariservices/messaging-between-the-app-and-javascript-in-a-safari-web-extension) · [App Group 权能](https://developer.apple.com/documentation/BundleResources/Entitlements/com.apple.security.application-groups) · [Safari 扩展运行](https://developer.apple.com/documentation/safariservices/running-your-safari-web-extension) · [Safari 扩展签名与分发](https://developer.apple.com/documentation/safariservices/distributing-your-safari-web-extension)

## 获准后前台复验

在独立账号或专用测试环境内打开获准签名的包含应用，确认已有离线校对模型。普通写作使用已获准的本机模型配置。按 Safari 正常流程启用扩展，并给下面的本机合成页面临时访问。结束时关闭自建标签、窗口和本机 HTTP 服务器。

```sh
python3 -m http.server --bind 127.0.0.1 --directory tests/safari-field 8765
```

1. 打开 `http://127.0.0.1:8765/fixture.html`。先在未授权页面和受保护字段验证无建议、正常 Tab。点击 Safari 工具栏 NotesCopilot，再在普通字段上按 Control–Shift–E。
2. 在单行字段将插入点放在 `前。` 后，移动指针到字段上。待出现 `留成 → 流程`，用 Tab 校正错词。用 Command–Z 确认一次还原。原光标处按 Control–Shift–I 可插入整句校对稿。
3. 在 textarea 精确选中第二行，不含换行。Control–Shift–I 把校对稿加在选区末尾，Control–Shift–R 替换该选区。两项分别做一次原生撤销核查。换到另一字段需重新按 Control–Shift–E。
4. 选择一段文字，再按 Control–Shift–U 打开写作菜单。确认发起写作后可编辑当前稿件，或用 F 追问。分别验证 R 精确替换、I 和 A 选后追加以及一次 Command–Z。在空字段或光标处重试 U，确认起草只需指令。结果回顾中的 I 插在原光标处，按一次 Command–Z 还原。
5. 重选、切换标签和窗口、改变原文、输入法组词、撤销字段或网页许可时验证旧结果退出。用页面下方的脚本选项测试站点拒绝和回填。在主动悬停和布局把字段移到静止鼠标下时分别测试 Tab。
6. 在明确允许桌面校对的独立环境复验未装扩展、页面未授权、切页、撤销扩展权限、禁用扩展和心跳中断。每次切换后在当前字段进行一次新的编辑，再观察红线和菜单「检查当前应用」中的状态。把没有稳定 DOM 标识的字段作为对照，核对交接时没有错误的字段归属提示。

## 后台夹具

```sh
node --test tests/safari-field/worker-test.mjs
bash tests/safari-field/run-webkit.sh /absolute/path/to/installed/ProofreadModel /path/to/new-evidence
node tests/safari-field/run-writing.mjs /path/to/new-evidence/Fixture.app/Contents/MacOS/NotesCopilot /absolute/path/to/installed/ProofreadModel /path/to/new-writing-evidence
```

JavaScript 测试提供模拟的 Safari 扩展 API。WKWebView 夹具使用不激活的 macOS 窗口、非持久网页数据和真实 WebKit 编辑命令。校对有真实 Core ML 和固定回执两组。写作保留 AppKit 面板、实际 HTTP 客户端和结果编辑，以固定回包的回环 HTTP 服务器代替生成模型。向写作命令追加 `--legacy`，可在当前 WebKit 中关闭新导航和可见性 API 来复跑兼容路径。Safari 宿主授权、系统键盘和焦点换手仍需真实 Safari 复验。
