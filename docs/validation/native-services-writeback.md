# 外部原生编辑器的 Services 写回验证

**当前不能用公开的 Services 传输安全应用已生成的 TextEdit 或备忘录建议。** 真实系统服务能同步返回纯文本和 RTF。AppKit 测试编辑器在选区稳定时能原生落字并一步撤销。建议所绑定的选区位置、字段身份和正文版本没有随回调输入传输。同文同样式在两个位置和两个窗口导出的全部数据逐字节相同。真实系统调用等待期间，源编辑器也实际执行了换选区、换首响应者和覆盖原词。本次提交收录可运行验证入口与记录。

## 复现

```sh
python3 -B tests/services-writeback/run.py build/native-services-replay --repeat 3
```

环境为 macOS 26.5.2（25F84）、Xcode 26.6（17F113）。需要系统自带的 **Convert Text to Full Width**。后台夹具用 `NSPerformService` 调用系统已有服务，每轮由系统转换七次。夹具用真实 `NSTextView` 导出合成文稿的选区，使用唯一命名板，测试结束调用 `releaseGlobally()`。夹具沙箱禁网络与 Apple Events，限制用户目录读写并使用独立临时目录。没有注册提供方、服务快捷键或安装应用。系统按需启动其现有的无界面转换提供方。夹具不启动 TextEdit 或备忘录。每轮 15 个合成窗口始终隐藏，退出前逐个关闭并记录，保留编译和运行日志。[AppKit 夹具](../../tests/services-writeback/Probe.swift) · [隔离运行器](../../tests/services-writeback/run.py)

## 系统传输和原生编辑的实测边界

| 场景 | 观察结果 |
| --- | --- |
| 接收者与传输 | 在非空可编辑选区，原生 requestor 接受纯文本或者 RTF 的收发组合。真实服务返回 `ａｂｃ` 与 RTF。`NSPerformService` 只改传入的板，源正文、选区和撤销栈当时仍原样。后台 Services 菜单没有实际生成条目，即使该系统服务在配置中显示为启用。 |
| 保持选区，替换一次 | 在真实服务返回后，由夹具对同一 `NSTextView` 调一次公开的 `readSelection(from:)`。从 `[3,3]` 替换为 `ａｂｃ`，光标到 UTF-16 `[6,0]`，记录一次正文变更。正文其他位置的属性、链接及附件保持。返回保留目标下划线，转换后目标字体从 `.AppleSystemUIFontBold` 换为 `PingFangSC-Semibold`，目标下划线颜色属性也有变化。一次原生 `UndoManager.undo()` 恢复全文及属性，撤销栈没有第二次写入。 |
| 同文不同位置，等待中换选 | 源选区 `[3,3]` 与 `[7,3]` 以及另一合成窗的选区导出相同的纯文本和 RTF。在真正的 `NSPerformService` 等待中，主线程定时回调也能把选区移到 `[7,3]`。返回后对原对象手动交付，实际替换了后来选中的第二个 `abc`。一次 Undo 恢复正文。 |
| 等待中更改正文 | 同一主线程在系统调用返回前把 `[3,3]` 改为等长 `xyz` 并重选。在夹具手动交付时，原生回读覆盖了 `xyz`。原生 Undo 恢复到用户的 `xyz`，说明它是独立编辑。 |
| 等待中换首响应者与另一窗输入 | 系统调用返回前，原窗口更换首响应者，第二合成窗口的编辑器收到普通 AppKit 文本插入。对原 `NSTextView` 手动交付仍改原字段。只撤销原字段校对，保留另一窗的新文字。两个合成窗口始终未成为系统 key window。 |
| 迟到与拒绝 | 真实系统返回晚于夹具自行设的 1 ms 截点。夹具拒绝交付结果，正文、属性、选区和 Undo 完整。这测的是调用者自己的截点。真实系统对不存在的服务返回 `false`，保留板与源文稿。Apple 转换服务自己的 `NSTimeout`、自制提供方拒绝、真实菜单取消均待测。 |
| 追加 | 夹具合成 RTF，把原区段和后缀合在一起，公开的原生接收接口实际重写选区，光标落到后缀末尾，可一步 Undo。原词保留字面值，部分属性在 RTF 往返中发生变化。公开回传没有“原样保留区段并只在末尾插入”的操作参数。 |
| 光标处插入 | 原生 AppKit requestor 在折叠选区拒绝收发型服务，接受纯返回型服务。夹具先取得系统结果，再把选区折叠并手动交付，在光标处实际插入且一步撤销。纯返回型请求缺少选区原文，无法由这条路径匹配既有建议。 |
| 悬停 Tab | 系统支持从原编辑器的 Services 菜单发起服务，公开的 `NSKeyEquivalent` 声明是 Command 组合。当前路径没有空选区的原词，没有悬停范围且没有 Tab 命令入口。这轮未跑物理 Tab 或外部应用的菜单动作。 |

三轮各 45 项断言。换选或改正文在调用开始后 14.56–19.04 ms 发生，系统于 115.59–123.83 ms 返回。断言包括复现换选后改错位置和覆盖等长新词，这些通过表示**反例重现**。稳定替换、手动交付、属性保留、Undo 和拒绝的观察边界以上表为准。真正调用的是系统传输。菜单到 requestor 的自动交付、物理快捷键、第三方宿主和产品入口均未由这个夹具执行。 [Apple 的服务调用和 requestor 生命周期](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/SysServices/Articles/using.html) · [Apple 的返回型 requestor 契约](https://developer.apple.com/documentation/appkit/nsservicesmenurequestor/readselection%28from%3A%29)

## 提交保护所需的条件

公开 provider 收到 pasteboard、由服务声明决定的 `NSUserData`、以及用于报告错误的参数。该契约没有从源选区导出时取得的正文版本、窗口、字段、范围或一次性建议身份。`NSApplicationIdentifier` 只筛选服务出现的应用。真实等待期间存在主线程可执行编辑的窗口。在 provider 额外读取前台应用或 AX 状态，仍是独立于后续宿主落字的查询。能发布的路线需要宿主在实际提交点核对原字段、窗口、文档版本、UTF-16 选区、原文和有效期，或者提供等价的原子条件编辑。此前集成工作区的迟到 AX 与 Paste 记录提供了独立反例，本轮未重复该试验。 [服务提供方签名](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/SysServices/Articles/providing.html) · [服务的参数、筛选及超时](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/SysServices/Articles/properties.html)

需要进一步检查真实菜单交付时，可在单独安排的前台用下列入口打开一个独立合成文稿。用系统现有的全角服务操作预选中的 `abc`，再走 Edit → Undo，并关闭文稿。入口会记录原生 `writeSelection` 与 `readSelection` 的实际数量和顺序。这次没有运行该前台入口。继续验证 TextEdit 与备忘录各自的 requestor 和原生 `⌘Z` 还需各自的隔离文稿与前台时段。要测自制 provider 的拒绝及 `NSTimeout`，还需允许在隔离登录会话发现并运行该 provider。

```sh
build/native-services-replay/services-probe --foreground-stock-menu
```
