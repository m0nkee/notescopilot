# Refine · 本地中文校对（预览）

**Apple Silicon，macOS 13 及以上。** 实时校对默认关闭。设置路径为「斜杠与文本扩展 → 本地中文校对（预览）」。初始宿主为 Apple 备忘录、文本编辑。选中最多 160 个字符，可在菜单栏或选区写作工具中主动运行本地校对。

- Apple 备忘录、文本编辑和 Chrome、Safari 本机测试页面的普通文本框均验证了接受、回读和撤销。受保护字段、浏览器地址栏、正在组词或无法确认文档身份时，实时校对会暂停。Orca、微信、飞书没有经本轮验证的自动写回；有可读选区时可手动校对并复制。
- 快检在本机使用领域 MacBERT 和中文 BERT 的 Core ML FP16 权重。断网可校对包括天气记录在内的文字，天气实况等事实需要另行核实。内存紧张时使用单模型排序或暂停。聊天使用的模型配置与此功能独立。
- 可选复核默认关闭。需要本机安装的 Ollama 和已核验的 `qwen3.5:9b` 权重。应用验证签名、模型清单和各层摘要，在独立的回环实例运行；超时、缺少权重或资源不足时保留快检。DMG 只包含快检依赖。
- 接受、明确误报和撤销分别记录在本机。可保护专名、保存仅对指定应用生效的自动改法、撤销阈值更新。一般反馈使用带本机密钥的摘要；明确保存学习样例时会保留原文与期望改稿。
- 固定评测的 300 条错句有 194 条首选改对，300 条正确句有 7 条被提示。目标为至少 240 条命中、至多 3 条误报。四应用 155 次预热输入有 142 次在 600 毫秒内出泡，Safari 首组中的 13 次预热到 3.4 秒仍未出泡。冷启动另计。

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
