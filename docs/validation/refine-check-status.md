# 编辑器边缘状态与逐次检查交付

## 行为

- 「在编辑器边缘显示校对状态」默认开启。实时推理仍沿用原有应用选择和隐私列表，用户可在设置中启用「检查所有支持的编辑器」。对于未纳入校对范围的普通编辑器，状态图标可以直接为该应用启用校对。受保护字段和隐私列表排除的应用不会被探测正文。
- 图标和详情使用不取得键盘焦点的 AppKit 面板，按当前编辑器的裁剪范围和屏幕可用区域摆放。只有面板完整容纳在编辑器及滚动条预留间距之外时才显示。组词、候选窗状态不明或附近没有安全空位时，可通过菜单「检查当前应用」查看状态。菜单「检查当前句」可主动启动句子检查，也可重试与当前样本仍一致的失败请求。
- 一个检查版本关联当前应用进程、窗口、文档与字段的已验证会话。控制器使用现有短样本证明文本版本，确认真实本地推理返回后再复核宿主和样本。详情列出版本、时间、耗时、请求范围、已检查的 UTF-16 句子范围及同一会话的上一条记录。多个句子受影响时，现有四句与三条建议上限仍然生效，详情只列实际完成的句子。
- 快速连续输入会合并或取代之前的版本。输入、换焦、丢失可读样本、笔记切换以及权限变化会撤销当前结果。自动应用、手动应用、撤销经过验证后会生成待检查版本。失败、超时、无合格句子、已检查无建议和已忽略都有独立状态。

## 集成

| 文件 | 接入位置 |
| --- | --- |
| `src/ProofreadCheckStatus.swift` | 内存状态及无界面几何规则。`ProofreadCheckBinding` 使用进程号及临时 UUID 标记一次已验证的窗口、文档、字段。`ProofreadCheckAttempt` 将异步结果绑定到一个版本。记录中没有正文、应用名、文档 ID、URL 或建议文本。 |
| `src/ProofreadHost.swift` | `ProofreadEditorFocus.focused` 复用现有 AX 查找与编辑性判断，单独提供结构和坐标。`ProofreadHost.bound(to:)` 继续负责编辑范围、网页和笔记身份检查。原有 `ProofreadHost.focused` 和写回限制保留。合入输入组时应在同一处保留 AX 宿主识别和写回保护。 |
| `src/LiveProofread.swift` | 在 AX 通知与看门狗处撤销或登记版本，从现有 `LocalProofreader.candidates`、可选本地复核和建议过滤的成功分支记录实际范围。准备、成功、失败及内存状态来自现有模型路径。可选资源安装方可调用主线程 `updateCheckModelAvailability(_:)` 发布下载状态。当前分支没有模型下载操作。 |
| `src/ProofreadStatusPanel.swift`、`src/main.swift`、`src/ProofreadSettings.swift` | 状态面板、菜单诊断和设置复用控制器报告。菜单只在当前前台宿主和其焦点仍能复核时发起检查。 |

此功能的元数据只在内存保留当前版本和上一版本。原有文本采样参与本机推断和身份复核。本次改动没有增加遥测、网络请求、历史数据库或打包步骤。

## 可复跑验证

工作树从 `02c0799184cd197e3eeac56a72b92b407299c258` 开始。`git ls-remote` 核实远端 v2.16.3 的解引用标签指向同一提交。Orca 在派工时报告了 setup 告警。源码构建使用工作树已有图标和本机 Xcode，模型测试使用已核验资源的工作树内副本，无需额外安装依赖。

隔离的源码构建成功，包的临时签名、应用配置和简体中文字符串文件通过校验。构建结果及测试日志保存在工作树忽略目录 `build/check-status-validation/`。

| 套件 | 实际结果 |
| --- | --- |
| `proofread-status-tests` | 35 项通过 |
| `proofread-inline-tests` | 324 项通过 |
| `proofread-tests` | 无模型资源时 21 项通过，使用已核验权重时 29 项通过 |
| `selai-tests` | 120 项通过 |
| `writeback-tests` | 177 项通过 |

```sh
scripts/run-tests.sh proofread-status-tests proofread-inline-tests proofread-tests selai-tests writeback-tests
NC_BUILD_OUTPUT="$PWD/build/check-status-validation/NotesCopilot-final.app" NC_CODESIGN_IDENTITY=- ./build.sh
codesign --verify --deep --strict build/check-status-validation/NotesCopilot-final.app
plutil -lint build/check-status-validation/NotesCopilot-final.app/Contents/Info.plist resources/zh-Hans.lproj/Localizable.strings
```

本机真实模型测试通过 29 项。使用仓库校验脚本将已发布模型复制进工作树，再使用合成输入运行 Core ML 测试。模型清单 SHA-256 为 `9553b3cea5096e02793fa32dbfe1df8bfba39f67dba504685a2f280c01ce91ec`。

```sh
mkdir -p build/check-status-validation
pack="$PWD/build/check-status-validation/ProofreadModel"
python3 scripts/copy-proofread-model.py /Applications/NotesCopilot.app/Contents/Resources/ProofreadModel "$pack"
NC_PROOFREAD_PACK="$pack" scripts/run-tests.sh proofread-tests
```

自动状态测试和真实模型测试在终端中运行，不启用辅助功能监听。原生窗口不抢焦、实际输入法候选窗、多屏拖动、缩放和各宿主的可达性留给协调端同输入组代码一起走查。AX 自定义控件若不暴露可编辑文本角色或有效范围，会通过菜单提供原因。未发出事件、长度不变且完全位于采样区间以外的编辑，无法由有界 AX 读取发现。
