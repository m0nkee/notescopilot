# Chrome 网页字段发行和撤销

当前源树没有经公开发行记录核实的 Chrome 应用商店扩展 ID。NotesCopilot 设置中的「Chrome 网页字段」会显示发行未就绪，直接运行 Native Messaging 入口也会拒绝连接。桌面校对和模型安装使用原有流程。

## 普通用户

1. 将 NotesCopilot 拷贝到本机可写入的应用程序目录，再打开该副本。在「设置 → 斜杠与文本扩展 → Chrome 网页字段」打开正式 Chrome 应用商店页面，在 Chrome 中选择添加扩展。商店安装无需开启开发者模式。
2. 回到 NotesCopilot 设置，选择「启用 Chrome 连接」。原有「本地中文校对」卡片显示模型准备状态。复用已准备好的本机校对模型。
3. 在需要校对的普通网页上点扩展工具栏按钮，再在目标字段里按 Control–Shift–E。网页或字段的授权可用同一个按钮或快捷键解除。
4. 更新或移动 NotesCopilot 后，打开新副本，在设置里选择「修复 Chrome 连接」。设置显示的是本机宿主注册状态。Chrome 是否已安装扩展、启用扩展以及当前页面是否授权，需在 Chrome 中确认。
5. 在设置里选择「撤销 Chrome 连接」。如需删除 NotesCopilot，先撤销再将 App 移到废纸篓。在 Chrome 的“管理扩展程序”内可以另行移除扩展。

「撤销」只删除本应用创建且内容仍一致的单个用户注册文件。Chrome 已打开的本应用宿主会重新核对连接，结束端口和当前网页授权。Chrome 扩展和本机校对模型保留。撤销连接对已发生的文字编辑无影响，成功的网页编辑可用 Chrome 原生撤销。已获准的桌面 AX 自动校对等扩展的短时租约结束后可重新接手。

将 App 直接从 Finder 删除后，残留注册的路径因缺少可执行文件而无法启动。如果在同一路径重装，旧注册仍需修复才生效。可打开重新安装的 App 执行撤销。故障诊断也可直接调用同一 App 的可执行文件：

```sh
/Applications/NotesCopilot.app/Contents/MacOS/NotesCopilot --chrome-field-connection-status
/Applications/NotesCopilot.app/Contents/MacOS/NotesCopilot --chrome-field-disconnect
```

如果 App 移到了另一个盘，使用实际的绝对路径。Chrome 连接仅涵盖 macOS 上正式 Google Chrome 默认的用户数据目录。同一数据目录下的 Chrome profiles 共享宿主注册，但分别管理扩展及页面授权。Chrome for Testing、Chromium、其他浏览器和自定义 Chrome 数据目录需要单独接入；本应用只管理默认目录。现有字段和 Chrome 最低版本边界见 [网页字段说明](README.md)。

## 宿主注册和维护

- 只在显式启用或修复时写入当前用户的 `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.notescopilot.chrome_field.json`。单个 `allowed_origins` 由打包进 App 的发行 ID 得到，`path` 是当前 App 内 NotesCopilot Mach-O 可执行文件的真实绝对路径。直接使用现有签名 App，不需要运行开发脚本、Node、Swift 工具链或单独签名的宿主下载。
- 正式 macOS Chrome 直接传入一个 `chrome-extension://<id>/` 参数。App 在启动界面或后台桌面服务之前核对这个参数、当前用户的注册文件和安装文件标识，随后进入已有的 stdio 和已安装模型分支。现有模型校验继续生效。Chrome 的扩展允许来源校验和 App 自己的检查都会执行。
- 注册文件的扩展属性记录本应用写入的内容和绑定的安装文件标识。已有其他同名注册、符号链接和内容被改写的注册会报告冲突，需要先查明其来源。默认 Chrome 目录内的其他宿主文件不参与操作。发现系统级同名注册时停止启用。位置或安装文件标识变更需要用户修复，避免删除后重装无意恢复授权。
- 开发组如需复用旧命令行夹具，必须另建带有 `NC_CHROME_FIELD_DEVELOPMENT=1` 的开发包。这个开关使已有测试启动器可用，并给 App 加上开发标记。DMG 打包脚本会拒绝有该标记的 App。常规构建拒绝旧启动参数。

[Chrome Native Messaging](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging) · [Chrome 扩展分发](https://developer.chrome.com/docs/extensions/how-to/distribute)

## Web Store 上传候选文件

```sh
python3 scripts/package-chrome-field.py build/NotesCopilot-Chrome-Web-Store.zip
python3 scripts/package-chrome-field.py --verify build/NotesCopilot-Chrome-Web-Store.zip
```

校验打印整个 ZIP 和每项内容的 SHA-256。ZIP 根目录包含 `manifest.json`、`field.js`、`worker.js`、128 像素 NotesCopilot 图标和许可证。源脚本原样写入。ZIP 使用固定文件顺序、时间和权限以及不压缩的存储方式。构建没有 Chrome 发行 ID、CRX 私钥、宿主配置、App、模型、夹具或开发工具。任何新增权限、入口或文件需要复核校验规则和以下说明。

| 权限 | 用途 |
| --- | --- |
| `activeTab` | 用户点击工具栏后临时访问当前标签页。 |
| `scripting` | 在获得授权的顶层文档注入扩展随包提供的字段脚本。 |
| `nativeMessaging` | 在字段授权后经 Chrome 的本机 stdio 与 NotesCopilot 通信。 |

冻结网页适配没有静态内容脚本、常驻站点访问或扩展网络请求。字段脚本选择明确启用字段中的当前短句或单行选区，借服务工作线程发给本机宿主的字段是 `id`、`live`、`text`，文本上限为 640 个 UTF-16 代码单元。请求不包含页面 URL、控件名、整页或完整字段内容；如果整字段就是启用的短句或用户选择了整个字段，所传文本可以等于字段内容。宿主返回同一请求的 ID 和可选的 UTF-16 范围、原词、替换词。扩展在页面内完成匹配与写入，原生撤销记录由 Chrome 管理。文档 URL 用于浏览器内部定位和授权绑定。冻结宿主读取已安装模型，无下载回退。NotesCopilot 主程序原有的模型获取和更新检查是独立流程。

无扩展或无字段授权时，原有桌面 AX 校对继续依据用户的允许范围、隐私设置及辅助功能权限运行。字段授权后，扩展申请当前浏览器进程的短时租约，等桌面撤下该字段的提示才发送正文。共享协调目录只保存进程启动身份、随机请求 ID、期限和撤销标志。正文、网页 URL 和选区不写入共享目录。某个字段明确撤销后，桌面可记住已核实的字段身份，其他字段仍依据原有规则处理。扩展断连时，桌面会等已发放的短时许可失效，再重新取得校对权。

已授权网页可按 Control–Shift–Y 打开本机校对结果面板。扩展在单独端口传租约及会话 ID、文本和是否为选区，文本仍限 640 个 UTF-16 代码单元。本机模型生成可编辑稿。用户提交后，同一连接回传稿件、写入方式及双方确认，稿件上限 4096 个 UTF-16 代码单元。Chrome 保留字段身份、原值和选区等写入校验数据。该路径使用本机校对引擎。发布者需要按实际上架版本填写披露，并从相同提交生成 ZIP。

Chrome 将可信编辑和 160 毫秒内的结果核验分别记录。页面同步或微任务回填时无需消费当次 Tab。页面通过随后运行的计时器回填时，当次 Tab 可能已消费，下一次仍走 Chrome 导航。观察期间用户主动输入或移焦会结束核验并保留新操作。核验窗口之后的网站改动由网页自身处理。

商店发布还需要产品方控制的发布者和扩展项目、上架说明及素材、适用于完整版本的隐私政策和披露、可供审核员使用的 App 安装包和演示方式，以及正式签名和审查。项目方应把从正式商店列表核实的公开 ID 作为 `NCChromeWebStoreExtensionID` 写入受版本控制的 `Info.plist`，然后构建签名，再用商店来源实测。勿用解压扩展、开发环境生成的 ID 或独立验收 ID 填写发行配置。

[Chrome 商店上传准备](https://developer.chrome.com/docs/webstore/prepare) · [activeTab](https://developer.chrome.com/docs/extensions/develop/concepts/activeTab) · [隐私披露](https://developer.chrome.com/docs/webstore/cws-dashboard-privacy)

## 隔离复跑

```sh
scripts/check-chrome-field-release.sh \
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' \
  /absolute/path/to/ProofreadModel \
  "$PWD/build/chrome-release-check"
```

输出目录必须为新目录。验证包含实机 Chrome、独立 HOME、独立浏览器配置、只允许回环网络、合成网页、独立签名测试副本和已验证模型。独立 Chrome 调试配置只链接到本轮临时 HOME 的宿主注册目录，从而读取 App 生成的同一份注册。开发者协议加载用于验收应用和宿主，商店安装需要另行完成。测试构建需要 Xcode、Python 和 Node。用户运行签名 App 和商店扩展时无需这些开发依赖。
