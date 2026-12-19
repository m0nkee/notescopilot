# 2.17.0 结果草稿按钮与 Tab 修复验收

修复从 `b1db52c` 增量提交。原草稿实现 `901f3ad` 和 Services 验收 `b1db52c` 均可从修复提交追溯。两处问题在同一套后台窗口夹具中先复现旧版，再验证修订。

## 原因与修复

旧版鼠标松开触发 SwiftUI 按钮事务。原生编辑器一直是首响应者，`NSTextStorage` 一度出现「心情」。这时存储通知立即清除建议，触发 SwiftUI 更新，在 `performValidatedReplacement` 返回前用仍为「新情」的绑定回填。原生写入此前已登记 Undo。相同正文的 R 快捷键在面板键盘事件中提交，绑定收到「心情」。委托拒绝编辑的实测还发现，AppKit 可以在返回拒绝时留下一个 Undo 条目。 [旧版逐事件日志](../../build/refine-draft-pointer-fix-20261219/gestures-baseline-02/oracle.log)

按钮在鼠标事务结束后的主队列重新核验原编辑器、UTF-16 范围、正文、属性、焦点和有效期。校对提交期间等 AppKit 完成变更与读回，先同步结果模型，再撤下建议。调用 AppKit 验证时暂停其自动 Undo 登记，读回确认后才向同一个 `UndoManager` 登记这一段的正反向属性文本和选区。撤销与重做继续用面板已有的文本变更通知同步模型。

旧版的 SwiftUI 进入通知会在布局更新时触发。575×490 的后台面板中，固定点击点 `(75.5, 52)` 被新行覆盖，期间没有新的鼠标移动事件。旧版显示 Tab，并将第二处「留成」改成「流程」。修订版以面板在建议行挂载后接到的鼠标移动授权，校验实际指针仍在同一可见区域。退出、滚动、布局位移、换卡、过期、组词与失焦会解除授权。长按只应用一次，下一次独立 Tab 送回原生文本编辑器。 [旧版判定](../../build/refine-draft-pointer-fix-20261219/gestures-baseline-02/verdict.json)

## 后台复验

| 覆盖 | 结果 |
| --- | --- |
| 真实按钮、MacBERT 与原生撤销 | 两次从 AppKit 鼠标事件命中 SwiftUI「校对」与「替换」按钮，校对 UTF-16 `[9,1]` 的「新」，局部替换为「心」，编辑器保留焦点，光标到 `[10,0]`。渲染后与 SwiftUI 正文逐字一致，完整属性检查和一步 Undo／Redo 通过。同文 R 对照通过。AppKit 拒绝不产生 Undo，已有 Redo 仍能恢复原编辑。 [MacBERT 实测](../../build/refine-draft-pointer-fix-20261219/final-macbert/verdict.json) |
| 静止指针、主动移入与下一次 Tab | 两句同文的光标在 `[18,0]`。建议行实际覆盖固定指针位置。第一次普通 Tab 插入制表符且两处「留成」保留。主动移入显示提示，带四个重复事件的 Tab 只改第二处，下一次 Tab 交回 AppKit。另测滚动、布局变化和刷新建议解除授权。 [鼠标及键位原始记录](../../build/refine-draft-pointer-fix-20261219/final-macbert/oracle.log) |
| 草稿 14/14 | I、A、R 的范围和位置、富文本、一步 Undo／Redo、混合格式、重新选择、换焦点、换窗口、到期、组词、正文改回和迟到建议。 [草稿矩阵](../../build/refine-draft-pointer-fix-20261219/final-draft14/verdict.json) |
| 外部结果能力 17/17 | `/insert `、全角别名、`/ins ` 与显式命令保留宿主正文、属性、选区和剪贴板，通过旧夹具复核其他结果命令。生产的原子宿主写入能力继续为 `false`。 [外部命令](../../build/refine-draft-pointer-fix-20261219/final-external17/verdict.json) |
| 外部原位写回保护 43/43 | 核对目标身份、错选区、受保护字段、组词、超时回执和无法落实写回时的原生输入。 [安全对照](../../build/refine-draft-pointer-fix-20261219/final-in-place/verdict.json) |
| 原生 Services | 现有三轮各 45 项通过，共关闭 45 个合成后台窗口。实际系统服务传输及宿主提交边界沿用 `b1db52c`，记录含旧位点反例。 [原始日志](../../build/refine-draft-pointer-fix-20261219/services) |

夹具使用 macOS 26.5.2，后台拒绝出网和 Apple Events，使用独立用户目录。按钮的 AppKit 按下、抬起和移动事件只送入夹具自身的 `SelectionKeyPanel`；每个面板位于所有显示器范围外且透明，进程禁止成为前台应用。焦点判定、可控时钟、鼠标当前位置和未消费键的末端交付由夹具提供。窗口号、关闭清单、模型来源、事件与写入时序都写入磁盘。实际桌面键鼠与输入法留给原验收器的专用时段，第三方宿主样本为 0。

## 后台复跑

从快捷键工作区根目录执行，输出目录每次取新名字。真实模型需要已验的安装版模型目录，其名称取自 `manifest.json` 的上一级。

```sh
python3 -B tests/result-write-capability/run.py build/replay-draft-before --source b1db52c --gestures
python3 -B tests/result-write-capability/run.py build/replay-draft-after --gestures
python3 -B tests/result-write-capability/run.py build/replay-draft-macbert --gestures --model-pack "$verified_pack"
python3 -B tests/result-write-capability/run.py build/replay-draft14 --draft
python3 -B tests/result-write-capability/run.py build/replay-external17
python3 -B tests/in-place-writeback/run.py build/replay-in-place
python3 -B tests/services-writeback/run.py build/replay-services --repeat 3
```

首条预期非零退出。重点看 `verdict.json` 中的两个 `button-replace-emoji` 和 `stationary-pointer-native-tab`，配合 `oracle.log` 对照文字、指针与窗口收据。

## 原验收器复跑

已在 `build/refine-draft-pointer-fix-20261219/independent-replay` 复制原验收器、资源和独立模型，保留其 bundle ID。测试副本按修订源码重编，使用本地临时签名并严格验签。原验收器可在获分配的前台时段，对此副本用原来有效的开发身份重签并执行桌面预检。以下命令只用于该前台验收时段。

```sh
replay="$PWD/build/refine-draft-pointer-fix-20261219/independent-replay"
scene="$replay/harness/candidate/DraftScene.app"
codesign --force --sign "$draft_scene_signing_identity" "$scene"
codesign --verify --deep --strict "$scene"
python3 "$replay/harness/run_scene.py" fixed-macbert --visible --variant macbert
python3 "$replay/harness/run_scene.py" fixed-stationary --visible --variant stationary
python3 "$replay/harness/run_scene.py" fixed-matrix --visible --matrix --live on
```

检查 `evidence/fixed-macbert/verdicts.json` 的 `real-apply-button-retains-editor-and-undo-redo`，以及 `evidence/fixed-stationary/verdicts.json` 的 `button-click-without-post-click-pointer-move-keeps-native-Tab`。矩阵覆盖 I／A／R、主动悬停、连发、换窗口和输入法。桌面预检和退出台账沿用原夹具。无需启动、安装或发布正式应用。
