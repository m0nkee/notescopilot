# 写作工具本机验收 · Local writing tools acceptance

2026-12-03，macOS 26.5.2，Apple Silicon。集成版本为 **NotesCopilot 2.14.2（build 25.1）**。`c09c697` 提供选区翻译和润色追问，`3d14544` 加入宿主诊断、双 M 和写回修复，`5405e01` 修复有选区时长按 M 的连发。测试使用安装在 `/Applications/NotesCopilot.app` 的签名程序。四个宿主使用临时窗口、测试笔记或空的聊天草稿。所有模型回答均来自本机回环 HTTP 端点。

## Chrome 与 Safari 顶栏

Chrome 159.0.8154.33 使用独立用户配置。Safari 26.5.2 使用独立窗口。测试向真实键盘事件流投递两次 M，在原生工具面板生成结果，再用键盘执行 R、A 或 I。顶栏由其位于浏览器工具栏、且不属于网页内容来识别。每次写回前后读取控件实际值，并独立核对原生复制、当前标签页 URL 和本地 HTTP 服务器的页面访问记录。

| 操作 | 两个浏览器都读到的结果 |
| --- | --- |
| 全选当前显示的网址，R | 整栏变为 `termAlpha first draft`。当前标签页仍显示最初载入的页面。 |
| 在待提交的完整网址里只选路径段 `host-41`，R | 路径变为 `/termAlpha first draft/unsubmitted-tail`，协议、主机和后缀保留。Chrome 把其中的空格复制为 `%20`。 |
| 在已载入网址的 `ho│st-41` 处起草，I | 顶栏显示 `hoQAst-41`，页面 URL 仍以 `/host-41` 结尾。Chrome 复制时会补回显示时省略的协议。 |
| 待提交的搜索词 `leftQA amber rightQA` | 全选后 R 只留下结果。只选 `amber` 时，R 得到 `leftQA termAlpha first draft rightQA`，A 得到 `leftQA ambertermAlpha first draft rightQA`。 |
| 空栏或搜索词中间起草，I | 空栏得到 `QA`。光标在 `leftQA │amber rightQA` 时得到 `leftQA QAamber rightQA`。 |
| 打开工具后按 Esc，或生成结果后按 Esc | 原文字、选区或光标保留。打开工具后直接取消没有产生模型请求。 |
| 结果出现后再移动光标或选区、修改原文、切换控件、切换窗口 | 两种浏览器各验八次，I 和 R 各四次。原控件和新目标保持原值，写回操作停用，C 仍可复制已生成结果。 |
| 在只读网页段落上双按 M | 两个浏览器均能翻译已选段落并复制结果，结果页只提供复制作为输出操作。网页输入框和顶栏分别操作。 |

每项以已载入的合成本地页面开始。操作期间两款浏览器都保持活动页 URL，服务器没有收到导航或表单提交。Safari 的准备步骤显式载入该页面。早期脚本在待提交的网址上按了浏览器的“重新载入”，这会打开栏中的草稿，该步骤已移出验收流程。

## 翻译、润色与实际 HTTP 请求

两个浏览器分别从 `leftQA amber amber rightQA` 的**第二个** `amber` 开始，选区的 UTF-16 位置为 13、长度为 5。每次从双 M 工具菜单调用翻译或润色，在正常结果编辑器里逐字把 `termAlpha` 改为 `termBeta`，连续追问两轮。第二轮端点故意返回 503，再从产品界面按 G 重试。四条流程实际收到 16 个 POST。[去重的完整请求体、逐次响应和摘要](writing-tools-25.1-http.json)

| 实际收到的请求 | messages 数量 | 端点核对 |
| --- | ---: | --- |
| 首轮 | 2 | system 和一条包含原选区 `amber`、相应翻译或润色指令的 user 消息。 |
| 第一次追问 | 4 | 保留前两条，追加手改后的 `termBeta first draft` 和第一问。 |
| 第二次追问 | 6 | 再追加第一轮回答 `NC round one revision` 和第二问。503 后界面保留上一稿。 |
| G 重试 | 6 | 请求体解析后的所有字段均与失败请求相同。没有重复追问或回答。 |

四次流程在明确写回前都保留原搜索词和第二个 `amber` 的选区。翻译按 R 得到 `leftQA amber NC final Translate rightQA`，润色按 A 得到 `leftQA amber amberNC final Polish rightQA`。宿主显示与原生复制一致。无选区起草时收到的 user 消息只有手输的 `Write QA`。还在两款顶栏实际调用了「解释」，逐条检查收到的消息，未见选区两侧的标记或页面 URL。启动及逻辑套件另有内存构造断言，上表来自端点收包。

## 输入与菜单检查

主机快捷键通过 WindowServer 的键盘事件测试。长按测试含初始 keydown、两个带系统连发标志的 keydown 和最终 keyup。对照组关闭同一安装包的选区快捷键，测试组每次确认只有一个 NotesCopilot 进程。输入源为系统 ABC 与简体拼音，组词和候选通过宿主的系统候选列表核对。下表记录真机软件事件，未使用人工物理键盘。

| 宿主 | ABC 单按、长按、连续输入 | 拼音单按、长按、组词及展开候选 | 两种输入源空闲时，有选区 MM / 无选区 MM |
| --- | --- | --- | --- |
| Apple 备忘录 4.13 正文 | 通过 | 通过 | 进入工具并用 Esc 保留选区 / 起草并以 I 插入 |
| Orca 1.4.287 空聊天草稿 | 通过 | 通过 | 进入工具并用 Esc 保留选区 / 起草并以 I 插入 |
| Chrome 顶栏 | 通过 | 通过 | 进入工具并用 Esc 保留选区 / 起草并以 I 插入 |
| Chrome 网页 textarea | 通过 | 通过 | 进入工具并用 Esc 保留选区 / 起草并以 I 插入 |
| Safari 顶栏 | 通过 | 通过 | 进入工具并用 Esc 保留选区 / 起草并以 I 插入 |
| Safari 网页 textarea | 通过 | 通过 | 进入工具并用 Esc 保留选区 / 起草并以 I 插入 |

单按产生一个 `m`。英数下连续输入 `mam` 保留顺序。备忘录、两款浏览器的顶栏与网页控件长按样本均显示一个 `m`，Orca 草稿显示 `mmm`，与关闭功能时一致。拼音的组合串显示为 `m m m` 或 `ni m m`，组词和选候选时保持输入。候选列表可由宿主窗口提供。旧实现只检查输入法进程的窗口，会吞掉组合中的两个 M。

六个控件还逐一比较了已有选区时的单按和长按，以及拼音正在组词、候选已展开时各自的单按与长按，共 48 个启用与停用对照。有选区的 Chrome 顶栏曾在拼音下只收到一个 `m`，关闭功能时为 `m m m`。修复后超时的按键从原键盘事件流交还，六个控件的 48 个结果均与停用时吻合。

备忘录与 Orca 草稿中的 `NC41 left amber right` 都验了 R 和 A。R 后为 `NC41 left termAlpha first draft right`，A 后为 `NC41 left ambertermAlpha first draft right`。在备忘录段内贴入普通富文本时，宿主曾在后缀前多出一个换行。修复后普通结果逐字一致，行内粗体 `**termBold**` 也保留样式和同段后缀。Orca 仅使用确认为空的聊天草稿，完成后清除合成文字，全程未发送聊天消息。

在真实菜单栏从 Chrome、Safari 先后打开「检查当前应用」。无浮钮的原光标显示可编辑及 I 的操作提示，选中五个字母时提示 R 和 A。选中只读段落时显示 27 个字符，提示写回未核实、可用 C 复制。另在暂时暂停及名单排除的 Chrome 窗口核对了原因、未知状态和设置入口，在备忘录核对了自动化权限和可编辑光标。菜单报告始终显示目标宿主，未展示原文。

## 安装及覆盖边界

十套逻辑回归共 **901 项通过**。启用独立 AppKit、WebKit 宿主和系统服务的启动回归 **255 项通过**。中英文各渲染 **27 个原生布局**。原生夹具曾在最后一次连发与抬键同时投递时少收到一次按键，关闭快捷键时亦可复现。两事件间隔 65 ms 后，用 65 ms 和 460 ms 两种首次连发间隔，在开启与关闭快捷键的四组各做 12 次，48 次都收到三个 M。测试调整见 `5137269`。最终签名程序的 65 组实机操作还覆盖了菜单、写回、只读及请求隐私。

本机候选使用 Apple Development 签名，应用签名 CDHash 为 `856618d5c099403d746e8575372ddcc0194aa8f0`。已核对 app 和 DMG 签名、arm64 架构、磁盘镜像校验及只读挂载后完整包与安装目录的一致性。下列哈希对应 build 25.1。[v2.15.0 正式版发布说明与校验值](https://github.com/m0nkee/notescopilot/releases/tag/v2.15.0)

| 校验项 | SHA-256 |
| --- | --- |
| 已安装及镜像内的可执行文件 | `8e690c9dbbda40162bb5ac0fa73d1b7d6c7338b8aebc5ee6cdac2b6f3572916b` |
| 签名 DMG | `4d7df5b04ea72f624a2b456f21f4afd13eb128899abdfd20f89713fa21eb660e` |

最后以原有配置重启，验收时仅有一个 NotesCopilot 进程。进程映射的文件与安装目录的可执行文件一致，Launch Services 返回 2.14.2（25.1）。再次在 Safari 的原生顶栏以双 M 打开起草面板并按 Esc，原有输入、光标和活动页面均保留。临时浏览器窗口已关闭，合成笔记已移入「最近删除」，回环端点已停止。持久偏好中没有测试模型。

此记录只覆盖所列系统版本、输入法和控件。第三方输入法、其他浏览器和其他版本没有实机数据。本机保留现有辅助功能与自动化授权，未在系统设置中撤销授权做拒绝态实测。公开发布、公证和下载分发另行处理。

## English

The installed Apple Silicon candidate was tested in real Chrome and Safari address bars as well as page textareas, Apple Notes and an unsent Orca draft. R replaced the exact selection, A appended at its end, and I inserted at the original cursor, including an empty address bar. Both browsers retained the active page. After the original text, selection, field or window changed, the result remained available to copy. The status menu identified the app that had focus before the menu opened.

Each browser sent two translation follow-ups and two polish follow-ups to an isolated loopback endpoint. The first follow-up used the manually edited answer. Retrying an HTTP 503 sent the same six-message request. Only the second occurrence of the selected word was replaced or appended to. The evidence file records received JSON and responses. Automated native keyboard events exercised macOS ABC and Pinyin. Other browsers, physical keyboards and third-party input methods were outside this run. [HTTP receipts](writing-tools-25.1-http.json)
