# 本地校对第 1–4 项联合验收

联合基线为 `02c0799184cd197e3eeac56a72b92b407299c258`。合并保留输入及行内交互提交 `ae9c14ac44b9d7f19e2bafa8919a4b72e74a0dd1`，以及状态提交 `21d3decf113a3344fd752154b3b290dab7b748ae`，两者为联合提交的直接父提交。模型分发及质量排序按各自分支继续开发。

## 联合行为

- 编辑器边缘状态和行内校对使用同一条 AX 焦点、通知与有界补读链路。全局或指定范围从同一设置取得。v2.16.3 的已保存应用列表、同版本默认范围和状态分支曾使用的全局开关均有迁移路径。显式新范围优先。边缘状态的开关独立于实时校对。
- 当前编辑器的进程、窗口、网页及文档身份决定会话。首次打开已有正文只建立基线。稳定的正文变更通过同一个入口发布 `$inputEvent` 并登记实际请求范围。独立版本的推理回执需再次核实当前会话及采样。旧回执不会污染切换后的字段，即使同一进程的两个字段正文相同。仅光标移动不会创建正文版本。长文如果移动到另一个采样区间，旧结果会退为待核实。
- 推理调用、结果过滤与逐句检查记录复用同一次本机检查。只有获得实际结果并核实文本后，句子才进入已检查范围。可选复核失败时保留通过核验的快检结果，错误显示为复核状态。成功且零建议、无合格句子、等待上屏、组词状态不可证、权限缺失、受保护字段、超时、忽略及待核实均有独立含义。多个受影响句子仍使用既有四句和三条建议上限，详情列出实际完成的范围。
- 滚动或布局变化会隐藏并按新坐标重放边缘状态与红线，保留已核实的检查记录。安全、敏感、搜索和浏览器地址字段在任何正文读取前排除。未启用校对或未授权自动校对的普通编辑器最多探测结构用于状态入口。「检查当前应用」附加的写作工具摘要只用设置和权限信息，避免诊断绕开输入组的敏感字段检查。
- 点击应用、原生 TextEdit 的 Tab 及逐次撤销沿用现场 AX 读回，核对字段、选区、完整版本、格式和精确范围。网页 Tab 不被校对拦截。有建议但正文过长、样式不可证或写回路径不安全时，可复制修正句。经过验证的写入和撤销记录为新版本，等待下一次实际检查。

## 交叉回归与复跑

```sh
scripts/run-tests.sh proofread-status-tests proofread-inline-tests selai-tests writeback-tests
pack="$PWD/build/refine-joint-validation/ProofreadModel"
mkdir -p "$(dirname "$pack")"
if [ ! -d "$pack" ]; then
  python3 scripts/copy-proofread-model.py /Applications/NotesCopilot.app/Contents/Resources/ProofreadModel "$pack"
fi
NC_PROOFREAD_PACK="$pack" scripts/run-tests.sh proofread-tests
NC_BUILD_OUTPUT=build/refine-joint-validation/MergedNotesCopilot.app NC_CODESIGN_IDENTITY=- ./build.sh
codesign --verify --deep --strict build/refine-joint-validation/MergedNotesCopilot.app
plutil -lint resources/zh-Hans.lproj/Localizable.strings
```

新增回归覆盖同一 `committed` 事件与检查版本绑定、打开已有正文无检查、组词阻断、选区移动合并、影响范围、实际零建议推理、滚动不使回执失效、同进程换框后的真实旧模型结果拒收、有界长文和应用范围迁移。模型测试从已发布包复制并校验资源，只用合成正文运行。原始日志在本工作树的 `build/refine-joint-validation/`。

| 检查 | 通过 |
| --- | ---: |
| 状态与布局回归 | 46 |
| 行内管线回归 | 347 |
| 选区及范围迁移回归 | 129 |
| 写回回归 | 177 |
| 本地模型套件（含真实 Core ML 推理） | 31 |

合并后的独立源码快照构建成功，`MergedNotesCopilot.app` 通过 ad-hoc 签名验证，应用配置与简体中文资源通过 `plutil -lint`。测试 runner、AppKit 输入夹具及应用源码通过 Swift 类型检查。模型清单 SHA-256 为 `9553b3cea5096e02793fa32dbfe1df8bfba39f67dba504685a2f280c01ce91ec`。状态接入过程中新增的选区移动回归暴露了一个边界错误。同一字符既属于已匹配前缀、又被重复识别为后缀时，会误丢部分已提交的插入。现在比较不跨已匹配前缀，并通过该回归。

## 最终集成接入点

- 分发方在主线程调用 `LiveProofreadController.updateCheckModelAvailability(_:downloadProgress:)`。实际准备、就绪和错误由现有本地引擎回传；下载方可发布 `.downloading` 和分数制 `0...1` 进度。未知进度显示活动指示。待分发方接好校验完成后的资源定位与引擎装载，再发布 `.ready`。联合代码没有下载器。
- 状态记录是内存中的前后两个版本，`$inputEvent` 只含范围长度或暂停枚举。可选复核从同一检查回执记录成功，质量分支可沿用当前本地推理返回接口。
- 前台实测仍由协调端独占验证。覆盖 macOS 真实输入法、组词及取消、听写和实际文本扩展，备忘录的真实文档切换和自动化权限，TextEdit 原生 Tab 和连续撤销，Chrome/Safari 的点击写回、原生 Tab、重新加载，Orca 与微信草稿，自绘编辑器和多屏滚动。飞书需要可用宿主和测试账号。宿主没有稳定文档标识、未公开预编辑标记、长文变化完全超出采样窗口，仍受 AX 可验证边界约束。
