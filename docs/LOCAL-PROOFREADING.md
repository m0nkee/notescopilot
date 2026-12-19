# Refine · 本地中文校对（预览）

**Apple Silicon，macOS 13 及以上。** 实时校对默认关闭。设置路径为「斜杠与文本扩展 → 本地中文校对（预览）」。初始宿主为 Apple 备忘录、文本编辑。选中最多 160 个字符，可在菜单栏或选区写作工具中主动运行本地校对。

- 本轮实机验证了文本编辑中样式一致的可编辑文本悬停后按 Tab 替换和撤销，以及 Chrome、Safari 本机测试页面普通文本框的点击应用和撤销。浏览器的 Tab 保留原生焦点切换。Apple 备忘录在初始范围内，其本机写回和撤销来自 v2.16.2 的验收。
- 本轮使用 macOS 简体拼音和 ABC 对照。正在组词、字段受保护、地址栏或无法确认文档身份时，实时校对会暂停。无法定位原词时可使用边缘提示，无法安全写回时可手动校对并复制。第三方输入法、网页富文本编辑器、Orca、微信和飞书缺少本轮自动写回验证。
- 快检在本机使用领域 MacBERT 和中文 BERT 的 Core ML FP16 权重。断网可校对包括天气记录在内的文字，天气实况等事实需要另行核实。内存紧张时使用单模型排序或暂停。聊天使用的模型配置与此功能独立。
- 可选复核默认关闭。需要本机安装的 Ollama 和已核验的 `qwen3.5:9b` 权重。应用验证签名、模型清单和各层摘要，在独立的回环实例运行；超时、缺少权重或资源不足时保留快检。Ollama 和复核权重由用户自行安装。
- 接受、明确误报和撤销分别记录在本机。可保护专名、保存仅对指定应用生效的自动改法、撤销阈值更新。一般反馈使用带本机密钥的摘要；明确保存学习样例时会保留原文与期望改稿。
- v2.16.2 的固定评测首选改对 194/300，正确句提示 7/300，仍距原质量目标 240/300 和 3/300 有差距。本轮实机验收中，31 次确切上屏有 30 次在各自试验时限内出现红线，另有一次超时。

## 模型安装与迁移

应用安装包和应用内更新使用同一个 `NotesCopilot-<版本>-arm64.dmg`。快检所需模型和词表通过独立归档发布，应用只携带索引、许可证和小型的离线评估用分数。准备完成后，快检可在断网时运行。

- 应用会在后台检查 `~/Library/Application Support/NotesCopilot/ProofreadingModels`、当前应用、应用程序目录、同目录中以 `NotesCopilot` 命名的旧应用及已挂载的 NotesCopilot 镜像。模型由版本与清单摘要共同标识。升级应用时，只要继续使用同一份通过校验的模型，就会复用它。
- 从 v2.16.2 或 v2.16.3 使用应用内更新时，新应用会在确认启动成功之前校验并保存更新器暂存的旧应用模型。更新器收到启动确认后才会删除旧应用。如果唯一的副本无法安全保存，旧更新器会回退，保留原应用及其模型。
- 手动替换旧版前，可保留旧应用或原版 DMG。例如退出旧版并将其改名为 `NotesCopilot-2.16.3.app`，再拖入新版本。新版可识别保留的旧应用，也可在校对设置中选择「导入本地模型…」，选取独立 TAR、v2.16.2/3 的已发布 DMG、旧应用或 `ProofreadModel` 文件夹。Finder 覆盖销毁了唯一副本时，离线导入需要从备份、另一份旧版 DMG 或预先保存的 TAR 恢复。
- 实时校对已启用、有允许的宿主且辅助功能可用时，或用户主动发起本地检查时，应用会先检查本机资源，有需要时也会查找下载目录中的正式模型 TAR 或 v2.16.2/3 的旧 DMG。缺失的数据通过固定的模型发布地址按字节范围获取。应用显示准备、下载进度、验证或失败状态。临时断网或关闭功能后，已保存的有效下载前缀可在重试时继续使用。模型请求不包含待校对文本、笔记、反馈或任何模型凭据。

## Build and publish the independent model

The application build uses Apple Silicon, Xcode command-line tools and Python 3. Use `./build.sh` and `scripts/package-dmg.sh` for the same application image used by the in-app updater. Both scripts reject legacy embedded-model metadata and model files. Packaging writes `NotesCopilot-<version>-arm64.dmg.sha256` alongside the DMG. Supply the production signing identities in the release environment.

1. Verify the published v2.16.3 DMG against its checksum (`e24387548b6614dc5d85f9801a4fb1eac8d6daddbbdf30e153c5552d3896802a`). Mount the image read-only and verify the app’s code signature. Use `NotesCopilot.app/Contents/Resources/ProofreadModel` from that image. The same model manifest shipped in v2.16.2.
2. Reproduce the artifacts and verify the archive, application index and checksum together.

   ```sh
   model='/Volumes/NotesCopilot 2.16.3/NotesCopilot.app/Contents/Resources/ProofreadModel'
   codesign --verify --deep --strict '/Volumes/NotesCopilot 2.16.3/NotesCopilot.app'
   scripts/release-proofread-model.py build "$model" build/model-artifact
   scripts/release-proofread-model.py verify build/model-artifact/*.tar build/model-artifact/*.manifest.json
   (cd build/model-artifact && shasum -a 256 -c *.sha256)
   scripts/check-model-delivery.sh "$model" "$PWD"/build/model-artifact/*.tar
   NC_PROOFREAD_PACK="$model" scripts/run-tests.sh proofread-tests
   scripts/check-model-upgrade.sh "$model"
   ```

3. Stage the three model assets on the separate `proofread-model-v1` prerelease using `scripts/release-proofread-model.py stage build/model-artifact --target <reviewed-commit>`. Review it, then publish the model prerelease with `gh release edit proofread-model-v1 --draft=false --prerelease --latest=false`. Keep the tag and asset bytes immutable after publication. The model prerelease stays outside the stable app update feed.
4. Check the published SHA-256. Issue a public GET for the model archive with `Range: bytes=0-511` and verify `206 Partial Content` with `Content-Range: bytes 0-511/436346880` and 512 bytes matching the same archive prefix. Verify the existing `/releases/latest` API still returns the stable app. Build, sign and verify the slim app, then publish the app DMG and its sidecar under the normal stable version tag. Check an independently installed old application receives its matching app DMG.

The TAR is deterministic uncompressed USTAR, includes 16 model files and the four [licenses and source notices](../licenses/proofreading/NOTICES.txt), and is 436,346,880 bytes. The archive SHA-256 is `152512678b0e28847480f3a4e0ee34cca06459565b13567b996a0117dea0dbf6`. The app pins the index SHA-256 `f0793330ac5baf2303c357c1da5e0152ec9fbb04b2f2f834d3345f1bc5bfcd94`, which specifies model version, allowed paths, byte ranges and file hashes. The old embedded model manifest is `9553b3cea5096e02793fa32dbfe1df8bfba39f67dba504685a2f280c01ce91ec`. Changing model content requires a new model tag, index and matching app pin. App releases can continue using an already published model tag. Older verified cache directories are kept for app rollback.
