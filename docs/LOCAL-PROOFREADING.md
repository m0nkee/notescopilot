# Refine · 本地中文校对（预览）

**Apple Silicon，macOS 13 及以上。** 实时校对默认关闭。设置路径为「斜杠与文本扩展 → 本地中文校对（预览）」。开启后可选「所有可用应用」或「指定应用」。从 v2.16.3 升级时，未保存过指定应用名单的设置使用全局范围，已保存的名单继续生效。暂停、应用隐私规则、安全输入和浏览器地址栏规则仍生效。选中最多 160 个字符，可在菜单栏或选区写作工具中主动运行本地校对。

- 正文变化可来自按键、粘贴、听写或宿主程序。实时校对等待宿主提供可核实的上屏状态。正在组词或宿主无法提供组词状态时会暂停。受保护字段、搜索框和浏览器地址栏保留原生行为。无法定位原词时可使用边缘提示，无法核实样式、版本或写回位置时可复制修正句。
- 悬停红线可查看单条建议，`⌃⇧⌘P` 打开全部建议。列表有多条时，按 `⌃⇧⌘` 加对应行的主键区数字 `1`、`2` 或 `3`，看到「已选」后再按 `⌃⇧⌘I` 在原光标插入建议文字，或按 `⌃⇧⌘R` 替换标记的原文。在文本编辑精确选中标记原文后，悬停卡提示的 Tab 也可用于替换。保存的改法会作为建议出现。浏览器保留原生 Tab。替换保留校对卡片的已核验撤销，插入使用宿主撤销。字段能力不足时可复制修正后的句子。
- 点击编辑器边缘图标或从菜单栏选择「检查当前应用」，可查看等待上屏、实际检查版本、时间、被检查的句子范围及建议数。窗口边缘没有安全空间时使用菜单栏。「检查当前句」可尝试重新核验光标处的句子。撤销适用于仍可核验的原字段和版本。
- 快检在本机使用领域 MacBERT 和中文 BERT 的 Core ML FP16 权重。断网可校对包括天气记录在内的文字，天气实况等事实需要另行核实。内存紧张时使用单模型排序或暂停。聊天使用的模型配置与此功能独立。
- 可选复核默认关闭。需要本机安装的 Ollama 和已核验的 `qwen3.5:9b` 权重。应用验证签名、模型清单和各层摘要，在独立的回环实例运行；超时、缺少权重或资源不足时保留快检。Ollama 和复核权重由用户自行安装。
- 接受、明确误报和撤销分别记录在本机。可保护专名、保存仅对指定应用显示的改法、撤销阈值更新。一般反馈使用带本机密钥的摘要；明确保存学习样例时会保留原文与期望改稿。
- v2.16.2 的历史固定评测首选改对 194/300、正确句提示 7/300。v2.16.3 的历史宿主验收有 31 次确切上屏，其中 30 次在各自试验时限内出现红线。

## 模型安装与迁移

应用安装包和应用内更新使用同一个 `NotesCopilot-<版本>-arm64.dmg`。快检所需模型和词表通过独立归档发布，应用携带模型索引、许可证和一小份离线回放评测数据。准备完成后，快检可在断网时运行。

- 应用会在后台检查 `~/Library/Application Support/NotesCopilot/ProofreadingModels`、当前应用、应用程序目录、同目录中以 `NotesCopilot` 命名的旧应用及已挂载的 NotesCopilot 镜像。模型由版本与清单摘要共同标识。升级应用时，只要继续使用同一份通过校验的模型，就会复用它。
- 从 v2.16.2 或 v2.16.3 使用应用内更新时，新应用会在确认启动成功之前校验并保存更新器暂存的旧应用模型。更新器收到启动确认后才会删除旧应用。如果唯一的副本无法安全保存，旧更新器会回退，保留原应用及其模型。
- 手动替换旧版前，可保留旧应用或原版 DMG。例如退出旧版并将其改名为 `NotesCopilot-2.16.3.app`，再拖入新版本。新版可识别保留的旧应用，也可在校对设置中选择「导入本地模型…」，选取独立 TAR、v2.16.2/3 的已发布 DMG、旧应用或 `ProofreadModel` 文件夹。Finder 覆盖销毁了唯一副本时，离线导入需要从备份、另一份旧版 DMG 或预先保存的 TAR 恢复。
- 实时校对已启用、打开可核实的允许字段且辅助功能可用时，或用户主动发起本地检查时，应用会先检查本机资源，有需要时也会查找下载目录中的正式模型 TAR 或 v2.16.2/3 的旧 DMG。缺失的数据通过固定的模型发布地址按字节范围获取。应用显示下载进度、校验、加载或失败状态。临时断网或关闭功能后，已保存的有效下载前缀可在重试时继续使用。模型请求只传输模型文件所需的范围信息。

## English usage and upgrade

Refine requires Apple Silicon and macOS 13 or later. It starts off. Enable **Local Chinese Proofreading (Preview)** in **Settings → Commands & Expansion**. Choose all eligible apps or a list of selected apps. Upgrading from v2.16.3 preserves a saved app list. If you never saved a list, enabling Refine uses the global scope. Pause and app privacy settings still apply.

- Type, commit an IME candidate, paste, dictate, or expand text in an editor where NotesCopilot can verify the committed text. Refine waits during composition and reports when the host cannot expose enough information to check. Secure and sensitive fields, search boxes, and browser address bars are skipped. Use the icon beside the editor or **Check Current App** in the menu bar to see the current state, check version, time, and verified sentence ranges. **Check Current Sentence** can retry a check at the caret. A zero-suggestion result applies to the listed sentences.
- Hover over an underline to see one suggestion, or press `⌃⇧⌘P` to see the whole list. With several suggestions, hold `⌃⇧⌘` and press the row’s number key `1`, `2` or `3` on the number row. When it shows **Selected**, press `⌃⇧⌘I` to insert its text at the original caret or `⌃⇧⌘R` to replace the marked text. In TextEdit, select the exact marked text before pressing Tab as shown on the hover card. Saved corrections appear as suggestions. Browsers keep native Tab behavior. Use **Copy corrected sentence** when the editor cannot support a verified write. For manual proofreading, select up to 160 characters and use **Proofread Selected Text Locally (Preview)**.
- The slim app checks for a local copy before fetching any missing model files. It shows download progress, file verification, and engine loading separately. The verified model runs offline. If preparation fails, retry in settings or use **Import Local Model…** with the standalone TAR, an original v2.16.2 or v2.16.3 DMG, an older app bundle, or a `ProofreadModel` folder. Optional Qwen review requires separately installed and verified local Ollama and Qwen3.5 9B weights.
- The in-app updater preserves the embedded model from v2.16.2 or v2.16.3 before the old bundle is removed. Before a manual replacement, keep a copy of the old app, original DMG, or standalone TAR for offline migration. Keep the verified models in `~/Library/Application Support/NotesCopilot/ProofreadingModels` when replacing or restoring the app.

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
   # Supply the model directory from each verified, read-only legacy image.
   model_2162='/Volumes/NotesCopilot 2.16.2/NotesCopilot.app/Contents/Resources/ProofreadModel'
   scripts/check-model-upgrade.sh "$model_2162" "$model"
   ```

   Check v2.16.2 against SHA-256 `924c022c89ef160789aa51d3ff56af192ff3bc5be735243e0eafd6b3e3997776` and verify its app signature before running the transaction fixture. Run that fixture as a normal noninteractive process with temporary storage. A sandboxed caller of `NSWorkspace` loses the startup arguments required by the published updater's receipt.

3. Stage the three model assets on the separate `proofread-model-v1` prerelease using `scripts/release-proofread-model.py stage build/model-artifact --target <reviewed-commit>`. Review it, then publish the model prerelease with `gh release edit proofread-model-v1 --draft=false --prerelease --latest=false`. Keep the tag and asset bytes immutable after publication. The model prerelease stays outside the stable app update feed.
4. Check the published SHA-256. Issue a public GET for the model archive with `Range: bytes=0-511` and verify `206 Partial Content` with `Content-Range: bytes 0-511/436346880` and 512 bytes matching the same archive prefix. Verify the existing `/releases/latest` API still returns the stable app. Build, sign and verify the slim app, then publish the app DMG and its sidecar under the normal stable version tag. Check an independently installed old application receives its matching app DMG.

The TAR is deterministic uncompressed USTAR, includes 16 model files and the four [licenses and source notices](../licenses/proofreading/NOTICES.txt), and is 436,346,880 bytes. The archive SHA-256 is `152512678b0e28847480f3a4e0ee34cca06459565b13567b996a0117dea0dbf6`. The app pins the index SHA-256 `f0793330ac5baf2303c357c1da5e0152ec9fbb04b2f2f834d3345f1bc5bfcd94`, which specifies model version, allowed paths, byte ranges and file hashes. The old embedded model manifest is `9553b3cea5096e02793fa32dbfe1df8bfba39f67dba504685a2f280c01ce91ec`. Changing model content requires a new model tag, index and matching app pin. App releases can continue using an already published model tag. Older verified cache directories are kept for app rollback.
