# NotesCopilot v2.21.0 架构总图

本图对应 [v2.21.0 发行版](https://github.com/m0nkee/notescopilot/releases/tag/v2.21.0)。默认分支承载本文档，源码链接固定到 [v2.21.0 对应提交](https://github.com/m0nkee/notescopilot/commit/379dcdf8d10dbba204114eee07fa3ee1cd953624)。

[![NotesCopilot v2.21.0 架构总图，展示写作与追问、备忘录、技能与加密记忆，以及设置和更新路径](notescopilot-v2.21.0.png)](notescopilot-v2.21.0.png)

[查看原图 PNG](notescopilot-v2.21.0.png) · [下载矢量 SVG](notescopilot-v2.21.0.svg?raw=true) · [下载离线交互版（ZIP）](notescopilot-v2.21.0-offline.zip?raw=true)

解压 ZIP 后，用浏览器打开其中的 `notescopilot-v2.21.0.html`。缩放和节点详情可离线使用，点击源码链接时需要联网。

## 功能路径

- **写作与审稿**　从菜单栏、快捷键、选区或 macOS 文字服务进入。选择工具或输入指令，核对本次材料，再交给配置的模型。审稿可编辑、预览、对照原文和差异，再复制当前稿。主面板可另存为一则新笔记。普通生成结果通过复制后粘贴使用。[请求材料](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/Chat.swift#L966-L1019) · [结果写入条件](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/SelectionAI.swift#L1598-L1625) · [复制与新笔记](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/Chat.swift#L720-L756)
- **备忘录**　资料库只读 Apple Notes 的 SQLite，完整笔记可手动载入主面板。斜杠可运行 AI 指令、原生格式或模板。模板写入须核验原笔记与光标，使用剪贴板或 AI 变量前须确认。[只读连接](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/LiberatorLite.swift#L118-L172) · [载入完整笔记](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/LibraryView.swift#L314-L329) · [Notes 命令](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/Slash.swift#L1214-L1298) · [模板变量确认](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/TemplateEngine.swift#L506-L546)
- **本机技能**　从符合条件的非空选区点「＋ → 技能与记忆」，选择拟回复、已启用的纯文字命令或本次要求。核对材料并确认自备的 Ollama 或 LM Studio 可离线运行后，请求只发往本机回环地址，结果可审阅和复制。[选区入口](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/SelectionAI.swift#L1162-L1180) · [回环服务](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/LocalDraft.swift#L30-L62) · [发送前确认](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/LocalDraftSession.swift#L424-L436)

## 哪些场景会用到记忆？

**上滑回看**是当前会话的界面记录。**随请求发送的历史**按入口和模式选用，最多带最近 12 条消息，通常是 6 轮。**本机长期记忆**是独立存储的短句，只在专用技能起草中随手选材料发送。[界面记录](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/Chat.swift#L481-L519) · [请求历史上限](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/Chat.swift#L925-L942) · [只使用手选短句](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/LocalDraftSession.swift#L120-L154)

| 场景 | 回看和请求历史 | 本机长期记忆 |
| --- | --- | --- |
| 选区翻译、润色、解释、自定义与 `F` 追问 | 同会话可回看。首次使用本次材料，追问可带近期历史和编辑过的上一稿。 | 普通请求不带短句。回到符合条件的非空选区菜单，可以另外点「＋」起草。 |
| 普通主面板与笔记库「载入 AI 面板」 | 正常按面板规则取材。连续模式沿用同一模型配置时才带近期历史。加载笔记后，由用户发起发送。 | 普通请求不带短句。 |
| 斜杠 AI 命令 | 主面板内使用面板规则。Notes 正文命令只用本次核验的材料和指令。 | 两种普通请求都不带短句。 |
| 浏览器扩展字段 | 标准安装包默认未接通。另行接通后，普通写作可按同会话规则追问。 | 接通且选区合资格时，可另行点「＋」进入本机起草。空光标起草没有「＋」，普通写作及追问不带短句。 |
| 「＋ → 技能与记忆」和设置中的「管理本机记忆」 | 本机起草使用当次核对的材料。设置中的管理入口用于查阅和编辑短句。 | 推荐不会自动勾选。每次默认 0 条，可手选最多 2 条，并且只随本机起草请求发送。 |

[选区追问](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/SelectionAI.swift#L408-L472) · [连续模式和 Notes 命令隔离](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/Chat.swift#L976-L1019) · [扩展接入选区工具](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/ChromeFieldDesktopSession.swift#L119-L140) · [＋入口](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/SelectionToolsView.swift#L518-L531) · [手选上限](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/LocalDraftSession.swift#L335-L347) · [管理入口](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/LocalDraftWorkspaceView.swift#L3-L26)

## 授权、服务与升级

- **按功能授权**　辅助功能用于选区、双按 `M` 与 Notes 斜杠。Notes 自动化用于确认笔记和新建笔记，受支持的 Notes 模板写入还需辅助功能。完全磁盘访问用于读取笔记库和 Notes 模板。直接在主面板输入和复制无需这三项权限。[权限用途](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/Views.swift#L1430-L1436)
- **本机与远程**　普通 AI 路径向用户配置的本机或远程 OpenAI 兼容服务发送选定的材料。本机技能走单独的回环服务。本机记忆以独立的 SQLite 保存加密条目和元数据，记忆密钥由 macOS 钥匙串保管，和只读 Apple Notes 笔记库分开。[模型配置](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/Chat.swift#L135-L169) · [记录封存](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/LocalMemoryDatabase.swift#L193-L235) · [钥匙串](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/LocalMemoryStore.swift#L443-L489)
- **网页字段写回**　标准安装包缺 Chrome 商店扩展 ID，也没有内嵌 Safari 扩展。Chrome 159+ 须安装匹配的正式扩展并接通带已验证 ID 的 App。Safari 需另行构建并签名的 App 与扩展、macOS 14 或更高版本和正确授权的 App Group。接通后仍须启用页面与字段，普通文本框、搜索框或文本域通过核验后才支持相应的插入、追加或替换。密码、敏感和只读字段不适用。[Chrome 接通条件](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/ChromeFieldRegistration.swift#L72-L143) · [Safari 打包](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/tools/safari-field/build-macos.sh#L33-L65) · [字段核验](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/tools/chrome-field/extension/field.js#L237-L329)
- **应用更新与记忆库迁移**　更新从 GitHub 获取，选择下载并重启后核验 SHA-256、版本和签名，由助手安装。提交完成才开放新版界面。启动确认失败时会尝试恢复旧 App 包。首次进入「技能与记忆」或「管理本机记忆」读取旧库，即使只查看，也会沿用原密钥迁移到 SQLite。迁移后旧版无法读写该库，应用包回退不会回退记忆库。[下载与 SHA-256](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/AppUpdater.swift#L344-L406) · [版本与签名](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/UpdateInstaller.swift#L147-L167) · [安装与恢复](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/UpdateInstaller.swift#L392-L429) · [启动保护](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/main.swift#L701-L729) · [首次读取与迁移](https://github.com/m0nkee/notescopilot/blob/379dcdf8d10dbba204114eee07fa3ee1cd953624/src/LocalMemoryStore.swift#L104-L153)
