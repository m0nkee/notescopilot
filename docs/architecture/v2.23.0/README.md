# NotesCopilot v2.23.0 · 分级自动记忆

> 这份说明对应 NotesCopilot v2.23.0 的版本源码（`20657abea9787a8fed4a64f8d4335659e9afb75b`）。默认分支发布项目说明。旧版见 [v2.22.0 共用记忆架构](../v2.22.0/README.md)。

[![NotesCopilot v2.23.0 分级自动记忆架构图，展示本机筛查、目的地授权、分级召回和旧稿处理](notescopilot-v2.23.0.png)](notescopilot-v2.23.0.png)

[原图 PNG](notescopilot-v2.23.0.png) · [矢量 SVG](notescopilot-v2.23.0.svg?raw=true) · [离线交互图 ZIP](notescopilot-v2.23.0-offline.zip?raw=true)

解压后打开 `notescopilot-v2.23.0.html`。可离线查看图、缩放、节点详情和关系。源码链接需要联网。

## 开启与当次停用

1. **先选写作模型。** 在菜单栏打开「设置 → 模型配置」，保存并选中当前写作配置。生成仍使用这个模型；若从「＋」独立起草，则在其面板选已确认可离线的回环模型。 [设置导航](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Views.swift#L1137-L1161) · [独立起草目标](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraftSession.swift#L482-L497)
2. **学习和引用分开开启。** 打开「设置 → 通用与诊断 → 本机记忆 → 自动记忆设置」，全新安装时两项均关闭，旧短句仍可手选。若要学习，先运行这台 Mac 上的 Ollama。在设置中填支持 JSON Schema 结构化输出的已安装文本模型名（可含标签）和本机端口，默认 `11434`，点「检查已安装模型并启用学习」。这里只填名称和端口，应用固定通过 `127.0.0.1` 调用 Ollama 的 `/api`，会检查模型文件是否已安装及是否声明远端来源。若要让普通写作自动引用，无论模型在本机还是远端，都要打开「自动引用全局偏好与相关记忆」，点「查看当前模型授权…」，核对当前模型、地址和远端提示，再点「授权目的地」。变更目的地、模型或会话配置里的 API 密钥、固定指令等相关设置后，按当前配置重新核对授权。已明确确认离线的「＋」起草使用自身的回环许可。 [默认状态与端口](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomation.swift#L52-L80) · [启用学习](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomationSettings.swift#L37-L59) · [引用设置与确认](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomationSettings.swift#L63-L97) · [绑定配置和校验](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomation.swift#L101-L137)
3. **查看、改私密。** 到同一张「本机记忆」卡片点「管理本机记忆…」。可搜索、按记忆类型筛选，并查看条目旁的「从我提交的请求学习」或「手动保存」。已人工修改的学习条目还会显示「手动修订」。打开短句的编辑按钮，把「记忆类型」改为「私密」并保存。场景条目可填写项目名称和截止日期。私密每次使用都要手选确认。 [管理入口](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraftWorkspaceView.swift#L3-L26) · [筛选和查看](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraftWorkspaceView.swift#L185-L223) · [类型、来源和编辑](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraftWorkspaceView.swift#L295-L353)
4. **只停用这次。** 启用任一自动功能后，在主面板或写作工具勾「本次停用自动记忆」。写作工具结果页与 `F` 追问从书签菜单操作。「＋」起草在模型区有同名开关。获准自动引用的 Notes 正文 AI 命令和 AI 模板，可在各自确认框点「继续，不附记忆」。这是确定停用本次新自动引用和学习的控件。若同时不想附手选材料，保持「下一次操作使用记忆」未勾选，弹出确认时选「继续，不附记忆」。要停止后续自动功能，到设置分别关闭学习和引用，也可撤销普通写作的目的地授权。若还要排除旧对话，点「新会话」并只提供本次材料。 [主面板](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Views.swift#L471-L507) · [结果页书签](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/SelectionToolsView.swift#L451-L465) · [写作工具菜单](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/SelectionToolsView.swift#L561-L586) · [独立起草](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraftWorkspaceView.swift#L140-L151) · [Notes 确认框](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/CopilotMemoryPanel.swift#L263-L283)

### 暂停、拒绝和只用本次原文

| 当次想做什么 | 可照做的写法或操作 | 本次发送范围 |
| --- | --- | --- |
| **继续改同一授权下的上一稿** | 正常追问「请缩短上一稿」。想跳过新自动记忆时，勾「本次停用自动记忆」。识别到仅暂停自动记忆的文字时也会跳过。 | 合规的普通历史可继续使用，包括原授权仍有效的自动引用稿。暂停会跳过新的自动引用及学习。手选短句或附上私人上一稿，仍须逐次确认。 |
| **拒绝引用已存记忆** | 写「本次跳过记忆」或「别参考任何已经保存的记忆」。 | 命中后跳过新自动引用和学习，不附手选短句、单独核准的上一稿或自动引用派生历史。合规的普通对话仍可随请求发送。 |
| **只用本次原文** | 如「只处理本次原文，逐字抄录」。主面板只加载这次需要的材料，写作工具只选要处理的原文。 | 命中后也排除更早的普通对话。当前任务、原文及此入口本来会发送的现有材料（如固定指令或主面板已附图片）仍可能发送，提交前请核对。逐字任务仍由所选生成模型处理。 |
| **普通润色，省去解释** | 如「润色这封邮件，不要解释」。 | 「不要解释」作为输出要求时仍可使用相容记忆。命中「不得列运费」等实质限制时，应用会检查候选规则是否相容，并过滤自动引用派生历史。 |

自然语言按实现内置的短语和规则匹配，改写、混写或换一种语言可能漏掉。需要确定跳过新自动记忆时用上面的控件。主面板和写作工具的「检查本次材料」按识别结果展示可发送的历史，拒绝记忆时手选区也会隐藏。 [文字匹配](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomation.swift#L217-L244) · [普通措辞与实质限制](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemorySignals.swift#L23-L44) · [候选冲突检查](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryMatching.swift#L215-L268) · [主面板历史和上一稿](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Chat.swift#L709-L737) · [主面板材料预览](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Views.swift#L497-L547) · [写作工具组合材料](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/SelectionAI.swift#L453-L478) · [拒绝记忆时的确认界面](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/CopilotMemoryPanel.swift#L37-L70)

### 本机生成模型地址

普通写作使用「模型配置」里的当前配置。独立「＋」起草接受 `http://127.0.0.1:11434/v1`（Ollama）或 `http://127.0.0.1:1234/v1`（LM Studio），也可用 `localhost`。留下空白的 API 密钥，填写实际已安装或已加载的模型名，再在「＋」面板确认该目的地可离线使用。本机学习使用上面单独的 Ollama 配置。 [本机学习的安装与来源检查](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryExtraction.swift#L552-L613) · [本机学习的固定请求路径](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryExtraction.swift#L653-L671) · [独立起草接受的地址](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraft.swift#L30-L62) · [启动起草时检查离线确认](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraftSession.swift#L482-L496)

## 三类短句怎么用

以下例子均为合成材料。在「管理本机记忆…」点「新增短句」可手填，初始类型为「私密」。要学偏好，可从下面的 [学习与核对示例](#学习与核对示例) 开始。

| 类型 | 合成示例 | 使用条件 |
| --- | --- | --- |
| **私密** | 「草稿中的临时内部称呼用青舟。」 | 旧版已有短句默认私密。每次在「下一次操作使用记忆」或「使用本机记忆…」手选、核对目的地并确认。独立起草可在自己的材料区手选。 |
| **全局偏好** | 「社区公告优先用短句。」 | 在与偏好相容的写作任务中自动引用。限定文种的全局偏好仍按文种匹配。 |
| **场景记忆** | 项目填「榆滩」，正文写「志愿者签到提醒用短句写清入口位置。」 | 可设截止日（含当天）。还要匹配本次任务的主题、前提和约束。过期不自动引用，仍可搜索和手选。相同文字可按不同项目或期限保存。 |

每次自动引用至多 **一条全局偏好和一条场景记忆**，可以两类都没有。手选合计最多两条，优先于自动引用。部分旧的学习条目重新筛查后仅能手选。 [有效期与正文处理](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryExtraction.swift#L536-L549) · [类型和上限](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryRecall.swift#L574-L600) · [手选上限与原文](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/CopilotMemory.swift#L19-L36)

**同一项目换了任务。** 把「跟进配送风险时，说明物料交付的延误」保存为「杉汀」项目的场景短句。「追踪发货隐患，交代滞后事项」有机会触发这条规则。只写发运通知、沿用版式或询问会议室，均不满足这个例子的前提。即使旧选区仍在谈配送风险，给出系统能识别的新任务主题后，也会优先按新任务核对前提。想复用时写清这次任务和适用情形。若需确定不加新自动记忆，用「本次停用自动记忆」并保持手选未勾选。这些例子使用合成数据。 [判断场景前提](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryRecall.swift#L210-L408) · [本次任务优先与主题证据](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryRecall.swift#L491-L555) · [同项目改换任务和版式的断言](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SQLiteMemory.swift#L504-L531)

**同一前提下改了顺序。** 在同一项目保存「跟进配送风险时，审签单归档在付款之前完成」。当任务同样是跟进发货风险，并要求付款前归档时，这条短句仍可用。改成付款后归档时，本例的反向顺序会在确定自动引用前筛掉，不进入后续向量评分，旧选区仍写着付款前也不会把短句带回。应用会分别识别前提和动作约束；自然语言的顺序、金额、权限和版式匹配只覆盖可识别写法，改写或换语言仍可能漏掉。若需确定不加新自动记忆，使用「本次停用自动记忆」并保持手选未勾选；已有普通历史仍可能参与，可开「新会话」并只提供所需材料。 [前提与动作分别检查](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryRelations.swift#L211-L466) · [冲突在召回评分前筛选](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryMatching.swift#L215-L250) · [顺序、金额和权限的配对断言](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SQLiteMemory.swift#L339-L374)

### 主题、前提和收件人

| 想观察什么 | 保存和试用 |
| --- | --- |
| **陈述与问句** | 在「榆滩」项目手填「如果出现交付延误，起草风险通报时先写影响范围。」试「为榆滩项目起草风险通报。交付已经延误。」。只问「交付延误？」、表示可能延误，或在任务中明确说没有延误，都不满足本例前提。明确的本次事实比相反的旧选区优先。 |
| **查发放规则与要求执行** | 在「雪棠」项目手填「设备领用表不得转发给临时搬运队。」问「雪棠项目的设备领用表可以发给临时搬运队吗？」可以带上这条规则。改成「雪棠项目有空的话想请你把设备领用表发给临时搬运队。」时，冲突的规则短句不自动附上，原任务仍照常发送。匹配看具体材料、动作和受众。无关规则的问句或顺带一句许可不能替另一个发送动作补足条件。 |
| **仅有项目名或短命令** | 只给「项目：榆滩。起草公告。」或没选正文就只输「润色」，示例中跳过自动附加。给任务写明具体目的，或选一段含待处理正文的合成材料，例如「项目：榆滩。周六暂停开放，周日恢复。」，再输「起草公告。」。写作结果上的「自动引用记忆」提示可用来观察是否应用。 |

规则召回影响附给写作模型的参考材料。表中例子适合在新会话中逐项核对，其他相近短句也可能参与。自然语言匹配有范围，换措辞或混写可能得到不同结果。 [事实和材料的测试](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SharedMemory.swift#L229-L279) · [收件人与规则问句的测试](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SharedMemory.swift#L346-L409) · [发放对象、动作和收件人](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryRelations.swift#L430-L452) · [无材料与短指令](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomation.swift#L140-L214) · [记忆状态提示](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomation.swift#L356-L366)

### 省略式请求、转换与文种

先打开自动引用，并在「查看当前模型授权…」核对当前写作配置。可在管理器里手填一条全局偏好「写周报时，先写需要主管决定的事项」。以下为合成示例，请在新会话逐项试用，查看「自动引用记忆」提示。其他相近短句也可能参与。

| 要写的内容 | 可以试的写法 |
| --- | --- |
| **用短指令写周报** | 选中「仓储安排已确认，预算方案仍等主管批准。」后输入「周报一份」。识别为报告类输出，可召回相容的全局偏好。只输入该指令且没有正文，或选区只有「项目：雪棠。」，均不会为这个例子自动附上短句。 |
| **把已有材料转成另一种文档** | 在任务框输入「请把以下材料整理成周报：仓储安排已确认，预算方案仍等主管批准。」。匹配全局偏好时看目标「周报」。例如把原报告的材料转成邮件时，可使用邮件偏好。完整转换请求后由冒号或换行引出的材料可以提供正文，但这条路径不按材料子句自动附加场景短句。 |
| **同一种文档的不同说法** | 将全局短句设为 `I prefer short headings in progress reports.`。可试 `Draft a weekly status recap.` 和 `Draft a weekly progress snapshot.`。两句均可识别为进度报告类输出。问具体事实，或发「通知已送达」之类陈述，不会因这次扩展获得全局写作偏好。符合材料条件的场景记忆仍走既有规则。 |

这次扩展针对获得授权的普通写作全局偏好。所谓「从记录整理邮件」需要源材料，描述「由档案室发邮件」则是在指明发件方。显式转换不会让原文成为任务或替用户授权。项目、前提、顺序、版式和接收方约束仍影响原有场景召回。自动学习或换一种措辞后匹配都没有保证。关键短句请用「下一次操作使用记忆」或「使用本机记忆…」手动选取，并核对材料与接收方。 [写作输出、问句与材料识别](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomation.swift#L140-L215) · [省略式、转换及发件方](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryRecall.swift#L36-L111) · [转换时的场景范围](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryRecall.swift#L492-L515) · [按目标文种选择全局短句](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryRecall.swift#L574-L596) · [本地输出句式断言](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SQLiteMemory.swift#L246-L289)

## 各入口的范围

| 入口 | 记忆使用方式与例外 | 本机学习的来源 |
| --- | --- | --- |
| **主 AI 面板、笔记库、面板 AI 斜杠** | 用菜单栏或 `⇧⌘Space` 打开面板，或从笔记库载入完整正文。按当前配置授权自动引用，也可打开手选窗。 | 仅直接填写和提交的任务字段。笔记、图片、回复、自动产生的斜杠指令不作为学习输入。 [载入笔记](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/main.swift#L688-L696) · [提交和学习入口](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Chat.swift#L1111-L1138) · [请求开始与学习票据](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Chat.swift#L1212-L1226) · [面板斜杠不标记为自写](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Views.swift#L1071-L1076) |
| **选区、空光标、文字服务和浏览器字段** | 点选区浮钮或双按 `M`。文字服务和支持的浏览器字段进入写作工具。专用浏览器字段仍需匹配扩展和授权。没有原文且只发「润色／翻译／解释／改写／精简」等受支持的短指令或短斜杠名时，跳过自动召回。 | 仅主动提交的自定义指令。选区、字段和内置工具指令不参与学习。 [常见入口](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/SelectionAI.swift#L1014-L1083) · [内置简短任务例外](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomation.swift#L140-L154) · [自定义提交](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/SelectionAI.swift#L1610-L1625) · [候选语句来源](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/SelectionAI.swift#L532-L541) |
| **结果页、`F` 追问和恢复** | 新追问可用同授权、符合任务限制的普通上下文。含手选材料或已另附私人草稿的上一稿在再次发送前须确认；重试、重新生成或继续不会再次自动检索短句。 | 合格的自写新追问才可能学习，恢复操作不重新提取。 [选区会话与恢复](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/SelectionAI.swift#L431-L495) · [主面板恢复](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Chat.swift#L1065-L1089) |
| **Notes 正文 AI 斜杠** | 在原笔记选命令。获准时「继续」允许自动引用，可点「继续，不附记忆」或「使用本机记忆…」。结果在独立命令窗口。 | 不学习命令和正文。 [正文命令和确认](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Slash.swift#L1310-L1355) · [独立命令请求](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Chat.swift#L1121-L1138) |
| **含 AI 槽的模板** | 确认继续后，获准时按每个待填槽的指令和原文分别匹配。失败重试只处理未完成的槽，保留已完成的结果，重试前可选继续不附记忆或核对手选。模板的选择窗口覆盖本次待做的槽，每个槽实际组包时都会跳过命中记忆拒绝规则的手选短句。 | 不学习槽指令、变量输入或结果。 [AI 槽与重试](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/TemplateEngine.swift#L436-L497) · [模板确认](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/TemplateEngine.swift#L662-L725) |
| **无 AI 槽的模板** | 明确手选并点「插入所选短句」，纯文本追加到 Notes。 | 不调用生成模型或学习模型。 [纯文本提交](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/TemplateEngine.swift#L493-L521) |
| **独立「＋」技能与本机记忆** | 有非空原文时在写作工具菜单点「＋」，选择自备的 Ollama 或 LM Studio 回环服务并确认可离线。可自动引用，也可暂停或手选。 | 成功的独立起草仅从主动填写的指令取候选语句。原文和技能提示不作为学习输入。 [独立入口](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/SelectionAI.swift#L1279-L1298) · [回环目标](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraft.swift#L30-L62) · [独立起草请求及学习](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraftSession.swift#L487-L546) |

## 资料去向与历史

| 环节 | 发到哪里、保留什么 |
| --- | --- |
| **分类前筛查和本机学习** | 只检查应用交给学习器的用户自写任务字段。选区、笔记、图片、附件、模型回复和工具代写的提示不交给学习器。程序先筛查具有独立长期意图的正文写法。通过筛查且生成成功后，只向已验证的回环 Ollama 发送对应的分类片段。下面的例子区分保留原句和外发片段。 [指令筛查与项目占位](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryExtraction.swift#L461-L528) · [生成成功后分类和写入](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomation.swift#L277-L310) |
| **本机召回** | 指令和适用的来源文本在 Mac 内参与匹配。识别出的项目名用于确定范围，并从主题和句向量的对比文本中去掉。共同项目、宽泛行业词或沿用版式本身不足以证明场景相关。可识别的适用前提还要检查本次任务是否符合相应主题和动作。系统可用时使用 macOS NaturalLanguage 的英语及简体中文同语种句向量。向量不可用时仍可用本机关键词。部分中英混合场景可凭共同项目或编号和实现覆盖的具体话题找到，覆盖范围限于内置规则。 [同语种系统向量与缓存](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryRecall.swift#L410-L468) · [项目名处理、前提过滤及匹配](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryRecall.swift#L491-L572) |
| **普通生成与独立起草** | 普通生成照常把当前任务及适用的笔记、选区、固定指令、附件和允许重放的历史发给已配置的模型，模型可能在远端。独立起草把本次原文、技能、指令和实际采用的短句发给已确认离线的回环地址。手填正文、学习条目的自动引用正文以及用户自己提供的材料各自独立，分类用的 `MX` 不改写当前任务或选区。 [主面板资料和引文组包](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Chat.swift#L1189-L1261) · [写作工具组包](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/SelectionAI.swift#L530-L575) · [独立起草材料](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraft.swift#L85-L134) |
| **本地历史** | 普通回答与手改稿可保留在主面板的连续会话里。使用自动记忆生成或继承前稿内容的回合带授权标记。手选或经确认附旧稿的回复走私密路径，可在这次会话界面回看，不进入普通重开恢复。具体发送边界见下文。 [连续会话的本地保存](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Chat.swift#L914-L963) · [旧稿确认及普通历史](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Chat.swift#L714-L738) · [私密路径与组包](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Chat.swift#L1233-L1257) |
| **记忆库与会话分别保存** | 短句及类型、项目和期限写入本机加密 SQLite，密钥由 macOS 钥匙串保管。复制、另存或写回会在相应位置产生独立副本。 [记录字段](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryStore.swift#L36-L85) · [加密写入](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryDatabase.swift#L200-L224) · [钥匙串](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryStore.swift#L546-L586) |

### 学习与核对示例

开启学习和引用，并授权写作目的地。用「新会话」分别试下列合成指令。前两步提交后，在「管理本机记忆…」查看是否有新的「从我提交的请求学习」条目。第三步查看生成结果的「自动引用记忆」提示。相近的既有短句也可能参与召回。

| 要验证什么 | 输入与预期 |
| --- | --- |
| **一次性起草** | 「为雪棠项目起草检修简报，先写维修经过。」照常生成。本例未表达独立的长期意图，因此这句不进入 Ollama 分类，也不会作为新偏好保存。 |
| **长期正文偏好** | 「在雪棠项目，今后写检修简报先写维修经过。」可进入分类。「今后」说明适用于后续同类写作。分类成功时，管理器保留这句原文和「雪棠」范围，分类模型收到「在MX项目，今后写检修简报先写维修经过。」以及分类提示。 |
| **下一次使用** | 新开会话，输入「为雪棠项目起草检修简报，本次正文先写维修经过。」。命中后，自动附加的短句是「今后写检修简报先写维修经过。」。项目名和 `MX` 都不在附加正文里。你在当前任务里写的「雪棠」仍会发送给生成模型。 |

像「写周报时先说结论」这样的通用文种习惯也可表达长期意图。单句注明项目、截止日或当次先后顺序，仍需独立的长期表达。可把通过筛查的偏好和「请起草一版。」分成两句。在受支持的写法里，起草句留在生成路径，偏好句可进入学习。旧学习条目会重新筛查，不再符合学习条件的条目仍可在管理器查看或手选。 [长期意图与正文写法门槛](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryExtraction.swift#L15-L25) · [预筛查、占位和原文](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryExtraction.swift#L461-L529) · [学得条目的复查和附加正文](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryExtraction.swift#L531-L549) · [雪棠正反例、旧条目与重开夹具](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SharedMemory.swift#L606-L697)

正文写法包括语气、人称、段落、标题、图标和文章先写什么。盘点、实际发文、选择发放渠道等外部作业不属于自动学习的正文偏好。试输入「以后先盘点箱子再写简报。」作为对照。识别到的截止日留在本机，分类提示只标记有无期限。分类返回须匹配应用预判的分类和原样片段。混进事实、示例、转述或个人材料时，已覆盖的形式会被拦在分类调用前，即使没有标点分句也可能被识别。只支持部分写法，不能依靠筛查识别全部敏感信息或中英混写。此筛查只限制本机分类路径，普通生成仍接收用户提供的任务和材料。 [筛查与是否已写入](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomation.swift#L277-L310) · [保留原句、分类片段和引用正文](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryExtraction.swift#L461-L548) · [分类提示与严格结构输出](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryExtraction.swift#L582-L650) · [具名和去项目正文的请求测试](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SharedMemory.swift#L282-L323) · [隐去期限及正反例](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SQLiteMemory.swift#L125-L238)

**手工录入的原文。** 对照上面的学习示例，在管理器里手填一条场景短句，项目栏填「雪棠」，正文只填「今后写检修简报先写维修经过。」。只有正文会作为短句附上。如果把「雪棠」或私密资料也写进**正文**，命中自动引用或在确认框手选后，发送的是所存正文，包含这些字。项目只写在范围栏时，范围栏本身不附作正文。手选学习条目也按管理器所存原文发送。将条目归为「私密」可改为逐次确认。 [手填与学习所得的自动引用区别](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryExtraction.swift#L531-L548) · [手选用所存原文](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/CopilotMemory.swift#L19-L36)

### 追问、回看与恢复

- **普通追问。** 用「杉汀」付款顺序示例先生成一稿，再在连续会话里编辑它。重开主面板后输入「缩短这段」，原授权仍有效时可以用这版手改稿。写作工具在同一结果窗口点 `F` 继续。勾「本次停用自动记忆」时仍可使用合规的普通历史。
- **相反要求或换项目。** 在上例改成「付款之后归档」，或输入「切换到棠原项目继续起草邮件」。命中冲突或换项目时不自动发出受影响的派生历史，旧稿仍可在本地回看。已标记为不再重放的内容不会因再次缩短、重试或重新生成而自动加回。新任务可以保留无关的合规普通历史。把换项目的句子放在「材料：」之后时，识别到的是引用材料，未必会被当作切换指令。若明确要附上一稿且任务允许，在「检查本次材料」里单独确认。只许本次原文时不会用这个入口加回。
- **手选或私密追问。** 在当前面板可以回看该轮。后续若要发回上一稿，需重新预览并勾「附上上一稿」。之前手选的短句需另行选择。主面板会清除普通会话的恢复记录，重开时不会恢复这一私密轮次。撤销授权或原重放许可失效时，旧自动稿可留在本地，失效授权下的派生稿不会自动发出。

[任务冲突、换项目及可发送历史](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomation.swift#L242-L275) · [主面板回看与重放资格](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/Chat.swift#L1213-L1276) · [写作工具 F 的旧稿确认](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/SelectionAI.swift#L431-L463) · [F 与主面板的重开及重试测试](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SharedMemory.swift#L736-L830) · [私密手选和重开测试](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SharedMemory.swift#L1318-L1391)

### 没有本机学习模型时

- **可以继续手选和自动引用已存条目。** 自动引用仍要开启并授权写作端点，独立起草仍要有已确认离线的回环生成模型。已有偏好的本机召回不依赖 Ollama 分类模型。 [自动召回入口](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomation.swift#L140-L154) · [系统向量与词法](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryRecall.swift#L416-L517)
- **旧 Ollama 的兼容条件。** 启用检查核对模型已经安装且未声明远端来源。真正学习还需要服务接受 `/api/generate` 的 JSON Schema 格式，并返回约定字段和精确引文。旧版本若拒绝结构参数、回复不合规或模型不可用，这次不写入，也不会改用无约束的分类重试。手选、已授权的短句自动引用和普通生成仍可用，生成仍需独立的可用写作模型。 [安装与结构化调用](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryExtraction.swift#L582-L650) · [旧版拒绝结构参数的模拟测试](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SharedMemory.swift#L1139-L1160)

## 纠正、清空与升级备份

- **纠正或改为私密。** 在「管理本机记忆…」编辑对应短句，可改正文、类型、项目及截止日，也可删除。保存的实际修改会将学习条目标为「手动修订」。编辑和清空会撤去旧自动引用稿的自动重放资格，原稿仍可能留在普通会话记录。清空时点「清空全部短句…」并确认，待处理的学习会被取消。若不希望以后新增，请一并关闭本机学习。备份、已复制或写回的文字及已发送给服务的内容有各自的副本。 [编辑、删除和清空界面](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraftWorkspaceView.swift#L247-L272) · [修订标记](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryStore.swift#L321-L331) · [停止学习与旧稿重放](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraftSession.swift#L361-L376) · [清空确认](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalDraftSession.swift#L587-L608)
- **空闲整理。** 开启学习后，启用学习、成功学习或某些手动修改会安排本机延时整理，不调用模型。在类型、项目和期限相同的条目中，仅合并通过复查、未被手动修订的学习重复项。规范化范围限于空白、句末句号和少量固定偏好措辞，保留较早条目。手动保存及私密条目保留。 [延时安排与跳过条件](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryAutomation.swift#L314-L344) · [合并条件与规范化](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryStore.swift#L337-L361)
- **升级、回退和备份。** v2.22.0 已有短句在 v2.23.0 按私密读取。若从更早的单文件库升级，应用首次访问有效旧库（包括读取）就会迁入 SQLite。全新空库在首次有效写入时建库。v2.23.0 可打开 SQLite 格式 1 和 2；当一次成功写入后的库含有项目或截止日，或保存了可并存的相同文字条目，数据库才会推进到格式 2。仅开启功能、查看短句或保存一条没有场景范围也不重复的短句，本身不会触发格式 2。v2.22.0 遇到格式 2 会拒绝读写。格式 1 即使能打开，旧版编辑也无法保留新版分类和学习字段。更早的单文件版本无法读写已迁到 SQLite 的库。需要保留回退副本时，应在升级前退出应用，完整保留该时点的记忆库目录（`~/Library/Application Support/NotesCopilot/Memory/`），并确保原来的钥匙串密钥仍可用。SQLite 库需要同一库的 `memory.sqlite3` 和配套 `v1.sealed`，后者承担迁移标记作用。新备份应保存整套文件，恢复需要原密钥和同一库的匹配标记；跨 Mac 恢复未经本页验证。还原完整旧备份会带回备份时点的短句，包括后来清空的内容。普通会话和手动导出的材料需单独管理。 [旧短句默认类型](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryStore.swift#L63-L82) · [SQLite 格式版本](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryDatabase.swift#L65-L81) · [写入时的版本门槛](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryDatabase.swift#L175-L204) · [数据库、迁移标记与密钥](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryStore.swift#L124-L136) · [首次访问迁移与首次写入](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/src/LocalMemoryStore.swift#L154-L211) · [成对恢复、清空与回退的夹具](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SQLiteMemory.swift#L1316-L1377)

## 验证范围

**本轮验证。** 在 Apple Silicon 的 macOS 26.5.2 上，对该提交的写作识别及本机召回做了定向复测。覆盖部分有材料的短请求、报告同体裁改写、按目标文种转换、问句以及未提供材料的对照。应用的发布构建目标为 Apple Silicon、macOS 13 或以上。完整应用、真实模型与所有平台组合不属于这次定向复测。入口、项目授权、持久意图筛查、手选、历史和备份沿用此前验证。 [应用最低版本](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/Info.plist#L19-L24) · [发布构建目标](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/build.sh#L16-L24) · [读锁夹具](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SharedMemory.swift#L662-L697)

这些结果仅覆盖合成用例。应用支持各入口的范围见上表，跨措辞、语言或模型的结果可能不同。 [本机筛查、期限、发放与冲突夹具](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SQLiteMemory.swift#L125-L376) · [主面板与写作工具恢复夹具](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SharedMemory.swift#L703-L830) · [本机写作学习与引用夹具](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/SharedMemory.swift#L504-L603) · [带结构参数的回环模拟](https://github.com/m0nkee/notescopilot/blob/20657abea9787a8fed4a64f8d4335659e9afb75b/tests/local-draft/run.py#L100-L131)
