# Refine · 本地中文校对（预览）

**Apple Silicon，macOS 13 及以上。** 实时校对默认关闭。设置路径为「斜杠与文本扩展 → 本地中文校对（预览）」。初始宿主为 Apple 备忘录、文本编辑。选中最多 160 个字符，可在菜单栏或选区写作工具中主动运行本地校对。

- 本轮实机验证了文本编辑中样式一致的可编辑文本悬停后按 Tab 替换和撤销，以及 Chrome、Safari 本机测试页面普通文本框的点击应用和撤销。浏览器的 Tab 保留原生焦点切换。Apple 备忘录在初始范围内，其本机写回和撤销来自 v2.16.2 的验收。
- 本轮使用 macOS 简体拼音和 ABC 对照。正在组词、字段受保护、地址栏或无法确认文档身份时，实时校对会暂停。无法定位原词时可使用边缘提示，无法安全写回时可手动校对并复制。第三方输入法、网页富文本编辑器、Orca、微信和飞书缺少本轮自动写回验证。
- 快检在本机使用领域 MacBERT 和中文 BERT 的 Core ML FP16 权重。断网可校对包括天气记录在内的文字，天气实况等事实需要另行核实。内存紧张时使用单模型排序或暂停。聊天使用的模型配置与此功能独立。
- 可选复核默认关闭。需要本机安装的 Ollama 和已核验的 `qwen3.5:9b` 权重。应用验证签名、模型清单和各层摘要，在独立的回环实例运行；超时、缺少权重或资源不足时保留快检。DMG 只包含快检依赖。
- 接受、明确误报和撤销分别记录在本机。可保护专名、保存仅对指定应用生效的自动改法、撤销阈值更新。一般反馈使用带本机密钥的摘要；明确保存学习样例时会保留原文与期望改稿。
- v2.16.2 的固定评测首选改对 194/300，正确句提示 7/300，仍距原质量目标 240/300 和 3/300 有差距。本轮实机验收中，31 次确切上屏有 30 次在各自试验时限内出现红线，另有一次超时。

## Offline release rebuild

An ordinary source build uses the existing Xcode command-line tools on an Apple silicon Mac. Without local model assets, the app builds normally and reports that the checker is unavailable when used. The build does not download weights. To reproduce the production model package, mount the signed **v2.16.2** DMG after verifying its published SHA-256 and use its `Contents/Resources/ProofreadModel` directory. The model importer uses Python 3's standard library. The application itself uses Swift and Core ML.

```sh
model="/Volumes/NotesCopilot 2.16.2/NotesCopilot.app/Contents/Resources/ProofreadModel"
codesign --verify --deep --strict "/Volumes/NotesCopilot 2.16.2/NotesCopilot.app"
shasum -a 256 "$model/manifest.json"
NC_PROOFREAD_PACK="$model" NC_BUILD_OUTPUT="build/release/NotesCopilot.app" ./build.sh
NC_PROOFREAD_PACK="$model" scripts/run-tests.sh proofread-tests
```

The manifest SHA-256 is `9553b3cea5096e02793fa32dbfe1df8bfba39f67dba504685a2f280c01ce91ec`. Its 15 entries cover both compiled models, their FP16 weights, the WordPiece vocabulary, confusion and frequency data, and the two production rankers. The smaller ranker supports memory-pressure fallback. The build verifies each copied file against this manifest. For a signed disk image, set `NC_DMG_SIGN_IDENTITY` to the same Apple signing identity used for the app and run `scripts/package-dmg.sh`. It writes the checksum after signing.

The proofreading resources and their changes are credited in the model notices. Full Apache and MIT license texts are included with the signed application under `Contents/Resources/ProofreadLicenses`. [Model sources and attributions](../licenses/proofreading/NOTICES.txt)
