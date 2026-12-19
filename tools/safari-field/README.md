# Safari 网页字段校对

原型面向 Apple Silicon 和 macOS Safari 26.2 或更新版本。Safari 工具栏授权当前 HTTP(S) 顶层页面。用户再授权所聚焦的普通单行文本输入框或 textarea，之后才读取该字段当前句子或用户选区。App 使用已经安装的本地校对模型。冷启动通过有界回读等待模型，续租和撤销仍可单独处理。扩展包没有模型，原生扩展进程没有网络权能，也没有安装 Chrome native host。

关闭应用、离开受支持的浏览器、文档切换或字段授权失效会使会话结束。Safari 已获得活跃写入租约时，桌面 AX 对同一浏览器进程让出编辑权。没有网页租约时，桌面沿用原有实时校对与隐私规则。浏览器端会再次检查原文、选区、焦点和权限，并用原生编辑命令提交。现场 Safari 实测要求见下文。

## 构建

在仓库根目录指定一个尚不存在的输出目录。需要 macOS、Xcode、Safari Web Extension Packager 和 Python 3。

```sh
bash tools/safari-field/build-macos.sh /path/to/new-safari-output
```

默认产物为 ad hoc 签名，只用来检查编译、包结构、资源、权能和无模型打包。具有真实 Safari 运行权限的构建，需要同一签名团队授权的 App Group、匹配的包含应用与扩展身份、对应的签名和装载条件。构建脚本接受显式的 `NC_SAFARI_SIGNING_IDENTITY`、`NC_SAFARI_APP_GROUP`、`NC_SAFARI_BUNDLE_ID`。它会嵌入扩展并签名，但不办理配置描述文件、App Group 注册或公证。组容器内 `ncs-field.socket` 的完整路径需符合 Darwin 本地套接字路径上限。未满足授权或路径要求时，网页没有可用租约。

正式分发应按 Apple 的规则选择 Mac App Store，或采用合规的 Developer ID 签名和公证。安装并启用只适用于明确获准的测试环境。扩展的宿主是实际 NotesCopilot 应用和其内嵌 `.appex`。[Apple 原生消息](https://developer.apple.com/documentation/safariservices/messaging-between-the-app-and-javascript-in-a-safari-web-extension) · [App Group 权能](https://developer.apple.com/documentation/BundleResources/Entitlements/com.apple.security.application-groups) · [Safari 扩展运行](https://developer.apple.com/documentation/safariservices/running-your-safari-web-extension) · [Safari 扩展签名与分发](https://developer.apple.com/documentation/safariservices/distributing-your-safari-web-extension)

## 获准后前台复验

在独立账号或专用测试环境内打开获准签名的包含应用，确认已有离线校对模型。按 Safari 的正常流程启用扩展。只给下面的本机合成页面临时访问，结束时关闭自建标签、窗口和本机 HTTP 服务器。

```sh
python3 -m http.server --bind 127.0.0.1 --directory tests/safari-field 8765
```

1. 打开 `http://127.0.0.1:8765/fixture.html`。先在未授权页面和受保护字段验证无建议、正常 Tab。点击 Safari 工具栏 NotesCopilot，再在普通字段上按 Control–Shift–E。
2. 在单行字段将插入点放在 `前。` 后，移动指针到字段上。待出现 `留成 → 流程`，用 Tab 校正错词。用 Command–Z 确认一次还原。原光标处按 Control–Shift–I 可插入整句校对稿。
3. 在 textarea 精确选中第二行，不含换行。Control–Shift–I 把校对稿加在选区末尾，Control–Shift–R 替换该选区。两项分别做一次原生撤销核查。换到另一字段需重新按 Control–Shift–E。
4. 在实际悬停和缩放/滚动把字段移到静止鼠标下时分别测试 Tab。切页、换焦、重选或组词后检查旧建议。用页面下方的脚本选项模拟拒绝、同步恢复、微任务恢复和延时恢复。
5. 再按 Control–Shift–E 撤销当前字段，或点击本页工具栏项目撤销网页授权。验证浏览器建议消失、没有重放按键。最后在未启用扩展的独立浏览器环境检查桌面 AX 的原有校对入口。

Control–Shift–I 和 R 使用离线校对稿。Safari 当前未接入 NotesCopilot 的生成式写作、编辑结果面板或追问。

## 后台夹具

```sh
node --test tests/safari-field/worker-test.mjs
bash tests/safari-field/run-webkit.sh /absolute/path/to/installed/ProofreadModel /path/to/new-evidence
```

JavaScript 测试提供模拟的 Safari 扩展 API。WKWebView 夹具使用不激活的 macOS 窗口、非持久网页数据、真实 WebKit 编辑命令和实际 Core ML。夹具模拟 Safari 扩展消息、焦点与外部键盘/指针交付，并另跑固定模型结果的对照组。它用于定位 WebKit 编辑栈差异，不能作为 Safari 宿主授权、真实按键或 Safari 集成的验收结果。
