# 选区写回与宿主事务门槛

本增量以 `87512a53dc64b6cfd1a4e4f039af173992231890` 为基线。原验收和失败记录保留。[历史快捷键验收](writeback-shortcuts-2.17.0.md)

| 操作 | 默认行为 |
| --- | --- |
| 写作结果的 `I`、`A`、`R` | 结果面板命令态显示复制及手动粘贴提示。在原字段里，组合快捷键交回宿主。反复按键不会发出写请求。 |
| 插入或追加 | 复制结果，在原应用把光标放到插入处或原选区末尾，再用宿主原生粘贴。 |
| 替换或撤销 | 复制结果或建议，在原应用精确选中待替换的文字，再用宿主原生粘贴。撤销使用宿主原生撤销。 |
| 实时校对 | 悬停和列表仍提供建议，可复制替换词或修正句。保存的改法显示为建议。Tab 继续交给宿主，卡片直接替换与逆向写入暂停。 |

Apple Notes、TextEdit、其他外部 AppKit 控件、Safari 和 Chrome 地址栏与网页输入框、Electron 编辑器及富文本控件均未启用跨进程写回。macOS 26.5.2（25F84）的离屏 AppKit 公布了 `AXReplaceRangeWithText`，对非空选区末尾的零长度请求报告成功，但正文无变化。同进程 AppKit 的 `performValidatedReplacement` 可写入并一次撤销，需要实际持有 `NSTextView`。系统 AX 接口未提供执行时比较文档版本、选区和原文的条件事务。其他 macOS 版本未实测。[AppKit 编辑接口](https://developer.apple.com/documentation/macos-release-notes/appkit-release-notes-for-macos-10_14?changes=l_9) · [AX 消息超时接口](https://developer.apple.com/documentation/applicationservices/1459345-axuielementsetmessagingtimeout?changes=l_4)

生产校对移除绝对范围派发。独立的自建 AppKit 双进程还复现了 `AXSelectedText` 在客户端超时后才第一次进入 setter，并按随后选区修改正文，或修改已经失焦的源字段。隔离命名剪贴板与自建粘贴按钮复现了迟到后写到另一输入框。后者没有验证系统菜单自身。它们分别构成已选文本写入和应用级 Paste 的宿主执行风险，默认路径均在派发前停用。读回只用于报告已发生的结果。

离屏 WebKit 的普通 `input` 在已有文字超出 `maxlength` 时，可拒绝或截断“原选中文字加结果”的替换载荷。产品未启用选区重放，富文本保留在原应用中，手动粘贴与撤销由编辑器处理。

## English

In result-panel command mode, `I`, `A` and `R` show copy and paste instructions. Copy the result and paste in the original editor. To append, place the caret at the original selection’s end. To replace, select the exact text and paste over it. Undo in the original editor. Live proofreading retains its suggestions and copy actions. Host shortcuts and Tab keep their native behavior.

External writeback is disabled for the current macOS hosts, including Notes, TextEdit, browser address bars, web fields and Electron editors. The macOS 26.5.2 AppKit fixtures confirmed host-local insertion with Undo and a separate AX acknowledgment that left the field unchanged. A separate two-process AppKit check demonstrated that a timed-out selected-text write could execute against a changed selection or an unfocused field. The named-pasteboard control demonstrated a late custom paste button reaching a second field. System Paste menu timing and other macOS versions remain unverified.
