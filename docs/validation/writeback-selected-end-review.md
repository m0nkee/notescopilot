# 选区写回与迟到范围操作

本轮以 `87512a53dc64b6cfd1a4e4f039af173992231890` 为基线。原验收记录继续保留。[2.17.0 快捷键验收](writeback-shortcuts-2.17.0.md)

| 操作 | 当前行为 |
| --- | --- |
| 普通结果的 `I`、`A` 或 `⌃⇧⌘I` | 在核验过的原光标插入。原文仍被选中时，先将光标放到原选区末尾，保持当前结果打开，再按 `⌃⇧⌘I`。字段、窗口、文档、正文或插入位置不匹配时可以复制结果。 |
| 普通结果的 `R` 或 `⌃⇧⌘R` | 只针对仍与原快照相符的精确选区。 |
| 实时校对 | `⌃⇧⌘R` 和卡片替换要求精确选中标记的文字。TextEdit 悬停 Tab 同样需要精确选中。无选区和浏览器的 Tab 都保留宿主行为。保存的改法以建议显示。 |
| 撤销 | 插入使用宿主原生撤销。校对卡片撤销要求精确选中更正后的词，写回前复核正文、样式和原字段。 |

Apple Notes、TextEdit、其他外部 AppKit 控件、Safari／Chrome 地址栏和网页输入框、Electron 编辑器及富文本控件均未获得选中后一次写入的能力。macOS 26.5.2（25F84）的离屏 AppKit 文本视图公布了 `AXReplaceRangeWithText`，但对非空选区末尾的零长度请求返回成功且正文未改变。同进程 AppKit 的 `performValidatedReplacement` 可正确写入并一次撤销。该方法需要实际的 `NSTextView`，Apple 的跨应用 AX 消息 API 没有文档版本条件或撤销已提交请求的契约。其他 macOS 版本未实测范围能力。[AppKit 编辑接口](https://developer.apple.com/documentation/macos-release-notes/appkit-release-notes-for-macos-10_14?changes=l_9) · [AX 消息超时接口](https://developer.apple.com/documentation/applicationservices/1459345-axuielementsetmessagingtimeout?changes=l_4)

纯文本网页控件也可能因 `maxlength` 等编辑限制裁剪“原选中文字加结果”的替换载荷。一组离屏 WebKit 对照在已有内容超出字段上限时，原选中的文字被平台删掉或裁剪。产品未启用这种重放。富文本不会借这一途径转换为纯文本。

生产校对移除了绝对范围派发。正文前缀变化、同长度词替换以及换窗后都不会有这类待执行请求。原有选择相对的 AX 写入和宿主 Paste 仍有独立的传输风险。当宿主延迟处理时，已选文本使用执行时的选区，应用级 Paste 还可使用执行时的焦点和剪贴板。离屏注入对照复现了这些顺序，未推断其在实际宿主的发生率。超时只能报告无法核验，不能取消已发送的动作。

本增量供安全复验。现有选择相对写回和 Paste 的迟到风险仍阻断发布验收。需要避免该传输链路时，复制结果后在原应用中定位，并用宿主原生粘贴和撤销。

## English

`I` and `A` share Insert. `R` requires the verified original selection. If the source remains selected, place the caret at its original selection end and press `Control–Shift–Command–I` with the result still open, or copy the result. When live proofreading has several suggestions, reopen the list and choose the intended row if moving the caret dismissed the card.

Live Replace and TextEdit hover Tab require the exact marked text to be selected. With an empty caret, Tab stays native. Browsers retain native Tab. Saved corrections appear as suggestions. Use the original editor’s Undo for an insertion, or select the exact corrected word before choosing **Undo correction** in the proofreading card.

One-key insertion from an existing selection remains unavailable in Notes, TextEdit, browser address bars and web fields, Electron editors, and other external fields. macOS 26.5.2 testing confirmed a host-local AppKit insertion with Undo and a separate accessibility acknowledgment that left the editor unchanged. Other macOS releases were outside the test run. Late selected-text and Paste delivery were reproduced as injected controls and remain release blockers. Copy the result and use the original editor’s Paste and Undo to avoid remote dispatch.
