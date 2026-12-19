# Refine 本地校对质量复核

基线为公开 v2.16.3 `02c0799184cd197e3eeac56a72b92b407299c258`。排序和实时策略在 `20e943d59382d80ad5e68bd259c176122e2f9606` 冻结。复用随包领域 MacBERT、中文 BERT、字典和排序树，模型清单 SHA-256 为 `9553b3cea5096e02793fa32dbfe1df8bfba39f67dba504685a2f280c01ce91ec`。

## 固定集结果

原 ECSpell 300 错、300 正复现 **194 条首选正确、7 条正确句误报**。新版本首选 **201/300**，误报 **7/300**，距验收线还差 **39 条首选命中**和 **4 条正确句误报**。新增 12 条首选命中，失去 5 条原先的命中。整句正确从 158 增至 167，错句静默从 96 降至 87，错句首条改错从 10 增至 12。同音错句首选从 149 增至 150/206，其他错句从 45 增至 51/94。法律、医疗、公文首选分别为 65→70、62→61、67→70，各域的误报仍为 3、4、0。

开发阶段先比较只移动偏置的方案。提高 0.50 对数赔率，ECSpell 开发集首选 209→218，误报 3→5。加上有上限的直接与掩码差值，初版为 216 和 3。收敛的冻结方案通过 Swift 实测得到 221 和 3。已试的原字词频惩罚和第二个树排序器组合收益较小，保留有限的模型差值。公开 CSC 的两个各 150 正、150 错开发半区合计首选 203→230、误报 6→5。内置反馈回放在 0.88 时的首选为 67→68/96，误报 2→5/96。

| 静态评测 | 错 / 正 | 首选正确 | 正句误报 | 整句正确 | 错句静默 | 错句首选改错 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 固定 ECSpell | 300 / 300 | 194→201 | 7→7 | 158→167 | 96→87 | 10→12 |
| 同域 ECSpell | 240 / 240 | 169→169 | 4→5 | 132→138 | 71→67 | 0→4 |
| 原独立 LEMON | 300 / 300 | 134→141 | 4→3 | 126→133 | 155→149 | 11→10 |
| 后封存 LEMON | 300 / 300 | 128→138 | 4→3 | 119→128 | 163→152 | 9→10 |
| 合成聊天、笔记和混排 | 9 / 15 | 7→7 | 1→0 | 7→7 | 2→2 | 0→0 |
| 早期合成样本 | 5 / 2 | 5→4 | 0→0 | 5→4 | 0→1 | 0→0 |

后封存 LEMON 的同音错句从 112→111/204，其他错句从 16→27/96。合成专名三句和三条正确混排句均安静，重复「在」的位置仍能选对。「手记」误报消失，两版仍漏掉混排中的「示列」。「到账以后我们在发货」从提示「再」变为静默，明确的进行时「我们在发货，请稍等」保持原字。

开发停顿面板 60 正、60 错，共回放 4,337 个前缀。句界及末次停顿的首选为 43→43、正句曾受扰 2→1。每八字停顿为 44→44、3→1。逐字停顿为 46→43、3→2，错句静默 10→11。350 与 900 ms 档的这三个逐字计数一致，超过模拟停顿窗口的观察数分别为 2→2 和 1→1。

独立停顿面板 60 正、60 错，共回放 3,639 个前缀。句界及末次停顿的首选为 23→28、正句曾受扰 1→1。每八字停顿为 22→27、2→1。逐字停顿为 20→24、5→4，错句静默 24→22。350 与 900 ms 档均为上述结果，逐字停顿有一次基线和一次新版观察超过模拟窗口。

另有五条合成逐字用例，共 46 个前缀。回放在「先去图书官」的第五个字记录到建议，在「今晚在来宾席等你」的第四个字仍记录到短暂误报。行内代码用例在片段闭合后的误报消失，首字停顿仍有误报。内存警告单模型回放在固定集为 179/300 和 11/300，和基线逐行判定一致。

## 性能、回归和范围

在 M1 Pro、16 GiB、macOS 26.5.2 上结束本任务其他模型回放后，依次用两个独立进程重放固定集。每个进程首句包含资源校验和加载，仍可能使用系统文件缓存。后续各 599 句为预热样本。引擎用时从调用 `LocalProofreader.candidates` 前到返回，加入 SQLite 的口径也包含现有语言保护与候选过滤。

| 计时或占用 | v2.16.3 | 本次 |
| --- | ---: | ---: |
| 进程首句引擎 | 1,503.82 ms | 1,688.34 ms |
| 预热引擎 P50 / P95 | 25.91 / 68.60 ms | 25.02 / 68.07 ms |
| 预热引擎和 SQLite P50 / P95 | 27.25 / 70.95 ms | 26.27 / 70.88 ms |
| 峰值物理占用 | 1,034.22 MiB | 1,032.58 MiB |

随包权重下 `proofread-tests` 42 条通过，`proofread-inline-tests` 324/324。首轮旧单模型包下 `proofread-tests` 37 条通过。发布基线的内置反馈分数可逐字节复现。离线隔离构建通过签名验证，中英文文案均随构建产物交付，中文字符串表通过 `plutil -lint`。

可选 Qwen3.5 9B 用已有的本机权重和单独回环进程，外网出站在沙盒中被拒绝。4 次合成请求中 2 次手动复核完成，1 次实时冷请求约 2.06 秒超时，1 次成功取消。进程关闭后拒绝新请求。独立复核把「审批留成」建议为「审批留存」，快检命中的「审批流程」仍按现有手动合并逻辑优先。

本项实际前台样本为 0。预热上屏到可见建议的 P95 ≤600 ms、真实宿主超时和菜单卡片写回由协调端的统一集成验收实测。此处的毫秒数均为离线命令行观测。

## 变更与接入

同一位置的各候选先取现有树的对数赔率，再比较直接模型和掩码模型各自对原字、替换字的支持。边界裁剪约束仅有一方进入前八时的影响。双模型的保守偏置和有限权重只用 ECSpell、公开 CSC 的既有开发分区选择。保留 0.88 默认展示阈值、原窗口和原推理次数。单模型和旧模型仍使用其原排序。

`LocalProofreader.candidates(_:)` 保持手动快检语义。`candidates(_:usage: .live)` 供已提交文字的实时入口调用。未结束的连续汉字尾部对缺少证据的同音改法降低置信度，位置范围仍以 UTF-16 表示。逻辑只看当前文字和现有快检结果。保留现有候选、模型及反馈诊断事件和阶段含义。宿主继续处理组词、取消、显示、确认、写回与撤销。

模型、显式保存的应用规则和可选本机复核继续使用现有保护和 SQLite 路径。增加对行内反引号片段、链接及显式 `@` / `#` 标识的保护。词典、范围锚定、已有专名保护、作用域、接受、明确误报和撤销记录继续生效。移除了「我们在发货」的固定加权，语境模型仍可根据上下文选择「再」。内置公开反馈回放沿用原 192 个样本，按新排序重新计算分数，历史个人反馈、保护词、阈值及回滚数据继续读取现有 SQLite 表。分发无需更换模型包或更新清单。

集成时在实时快检调用保留 `usage: .live`，手动入口保留原签名。`model-request` 标记进入引擎，`model-predict` 的完成计数是原始候选量，`ranking` 继续记录通过阈值、保护和反馈后的数量。宿主侧 `candidates eligible` 仍在可选复核和渲染之前。显式列源文件的编译目标须加入 `src/ProofreadRanking.swift`，`build.sh` 的 `src/*.swift` 已覆盖。同步使用更新的 `resources/proofread-replay.json`。

## 方法与复现

固定集、同域、既有 LEMON 和后封存 LEMON 均来自此前本机实验留存。固定集和两个 LEMON 集只在代码冻结后用于验收，未用于选常量或新增语言规则。已有独立集是本次调参之外的样本，旧实验曾报告这些集的基线。全量静态回放逐行保留原分母。正确句出现任一建议即计误报。错句须第一处可见替换在正确 UTF-16 位置写出金标，整句命中另计。

每个进程用临时 SQLite，系统沙盒拒绝出站连接。逐字回放直接运行生产句段提取、模型、排序和反馈过滤。每字、每八字及句界观察 350／900 ms 两种停顿，末次观察 2 秒。观察窗口用 185 ms 的最低就绪模型，超过该时间的样本用实测引擎和 SQLite 时间加模拟的 105 ms 延迟。真实 AX、UI 绘制和宿主超时不在此指标内。

在新源码目录编译，`baseline` 指未改动的 v2.16.3 源码目录，`model` 指原发布包的 `Contents/Resources/ProofreadModel`，`data` 指原试验缓存 `build/proofread`，`out` 指隔离输出目录。

```sh
swiftc -O "$baseline"/src/{ProofreadEngine,ProofreadContext,ProofreadFeedback,ProofreadInline,ProofreadSentence}.swift \
  tools/evaluate_proofread.swift -o "$out/current-baseline-replay"
swiftc -O -D NC_PROOFREAD_RANKING \
  src/{ProofreadEngine,ProofreadContext,ProofreadFeedback,ProofreadRanking,ProofreadInline,ProofreadSentence}.swift \
  tools/evaluate_proofread.swift -o "$out/final-replay"
for route in current-baseline final; do
  /usr/bin/time -l /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network-outbound)' \
    "$out/$route-replay" whole "$model" "$data/ecspell/holdout.json" "$out/$route-fixed.json"
done
python3 tools/summarize_proofread.py "$out/current-baseline-fixed.json" "$out/final-fixed.json"
/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network-outbound)' \
  "$out/final-replay" whole "$model" "$data/ecspell/replay.json" \
  "$out/feedback-quality.json" "$out/proofread-replay.json"
cmp "$out/proofread-replay.json" resources/proofread-replay.json
env NC_PROOFREAD_PACK="$model" \
  /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network-outbound)' \
  scripts/run-tests.sh proofread-tests proofread-inline-tests
env NC_PROOFREAD_PACK="$model" NC_BUILD_OUTPUT="$out/NotesCopilot.app" NC_CODESIGN_IDENTITY=- \
  /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network-outbound)' ./build.sh
codesign --verify --deep --strict "$out/NotesCopilot.app"
```

替换输入可重放 `quality/dev.json`（开发）、`quality/blind.json`（ECSpell 预留）、`quality/confirmation.json`（原 LEMON）和 `decision/sealed.json`（后封存 LEMON）。使用 `fallback` 重放内存警告的单模型模式。使用 `pauses` 与 `summarize_proofread.py --pauses` 重放逐字停顿。开发停顿面板为既有 `decision/pause-probe.json`。独立停顿面板在后封存 LEMON 内，按合同、医疗、新闻及正错标签分六层，每层取 `SHA256("refine-v2.16.3-pauses/" + id)` 最小的 20 条。固定集、后封存 LEMON、独立停顿面板的 SHA-256 分别为 `9ee35c93073ffd61fb2aedb1920e6e9a43c302f5a4284b130f4bde7f6ce7e526`、`12251c84207883fe555af3383f1e2bed7056d3022647e5db3e84887ed1392a0c`、`df4449b05cbb4bb9ede5641167df79749ecb8f89a29ab15f03eb527afdf74862`。

可选复核冒烟检查使用早期试验源码的 `tools/proofread/check_review.swift`。保留该脚本为 `$old/tools/proofread/check_review.swift` 后，可在新源码目录用以下命令重放。

```sh
swiftc -O src/{ProofreadEngine,ProofreadContext,ProofreadRanking,ProofreadReview}.swift \
  "$old/tools/proofread/check_review.swift" -o "$out/check-isolated-review"
/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network-outbound)(allow network-outbound (remote ip "localhost:*"))' \
  "$out/check-isolated-review"
```
