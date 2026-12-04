# 写作工具窗口拖动验收

在 Apple Silicon Mac 的 macOS 26.5.2（25F84）上，独立的启动测试应用打开了产品的 `SelectionKeyPanel`。测试使用合成 Notes 选区和 18 段固定回答。内建显示器为 1728 × 1117 点，可用区域为 1675 × 1084 点。

测试先确认拖动起点命中本测试窗口，再经 WindowServer 发送左键按下、拖动和松开事件。表中的手动尺寸来自原生拖动循环，每次拉伸均收到 `NSWindow.didEndLiveResizeNotification`。拖动标题区时，窗口向右移动 40 点、向下移动 20 点，宽高保持原值。截图按窗口号截取，随记录附上的 JPEG 按每点一个像素缩放。

| 操作 | 窗口宽 × 高（点） | 窗口截图 |
| --- | --- | --- |
| 从选区打开工具，拖动右边缘拉宽 | 340 × 255 → 520 × 255 | [打开时](tool-window-resize/01-menu.jpg) · [拉宽后](tool-window-resize/02-menu-wide.jpg) |
| 按 `R` 润色，等待长结果 | 520 × 255 | [结果继承菜单尺寸](tool-window-resize/03-review.jpg) |
| 拖动结果页右下角，增加宽高 | 520 × 255 → 600 × 435 | [增高后](tool-window-resize/04-review-tall.jpg) |
| 将左边缘向右拖至最小宽度 | 600 × 435 → 320 × 435 | [同一段从两行换成三行](tool-window-resize/05-review-narrow.jpg) |
| 用鼠标滚轮向下阅读，编辑回答，再按 `F` 追问 | 320 × 435 | [滚动后](tool-window-resize/06-review-scrolled.jpg) · [追问输入框](tool-window-resize/07-follow-up.jpg) |
| 在英文界面向上拖动底边至最小高度 | 320 × 435 → 320 × 180 | [最小结果窗口](tool-window-resize/review-minimum-en.jpg) |
| 新建通用指令，拖动左下角，再生成并追问 | 340 × 72 → 440 × 182 | [新指令](tool-window-resize/08-standalone.jpg) · [拖动后](tool-window-resize/09-standalone-resized.jpg) |

缩窄后，正文可视区从 576 点宽变为 296 点宽，原生文档视图的测量高度从 660 点增至 735 点。滚轮将第 10 段带到可视区顶部，返回、重新生成、追问、追加、替换、复制仍在窗口内。窄窗内的选区工具可以按字母调用。[英文窄窗菜单](tool-window-resize/menu-narrow-en.jpg)

编辑时光标保留在原生文本编辑器，按 `Esc` 退出输入后，`F` 聚焦追问框，再按 `Esc` 返回同一尺寸的结果。新会话按内容计算默认尺寸。同一组 Notes 样例在首次打开时为 340 × 255 点，直接生成结果时为 600 × 258 点。将通用指令框只拉宽到 400 × 72 点时，结果页保持 400 点宽，并为正文和操作栏留出最小高度。返回编辑指令时恢复到 400 × 72 点。

在能向 WindowServer 发送鼠标事件的 macOS 图形会话中运行以下命令即可复查。设置截图目录时，脚本会将各步骤的原始 PNG 保存至其 `resize/` 子目录。

```bash
NC_TEST_TOOL_RESIZE=1 NC_SELECTION_PREVIEWS="$PWD/build/tool-window-previews" scripts/check-startup.sh
```

本次运行通过 144 项检查。另以 `NC_TEST_INPUT_FIELDS=1 NC_TEST_GLOBAL_KEYS=0 scripts/check-startup.sh` 验证独立输入宿主，232 项通过，包含工具接管键盘焦点后的选区校验、替换和追加。此组通过面板入口调用工具，全局双按键注入单独可选。
