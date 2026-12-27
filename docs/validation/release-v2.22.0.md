# NotesCopilot v2.22.0 发行验收

版本 2.22.0，构建 38，面向 Apple Silicon 和 macOS 13 或更新版本。正式标签对应源码提交 `b142eaa70b8831a395434e087b76a7b4501be184`，从 v2.21.0 发行分支继续。应用标识为 `local.notescopilot.app`。App 与 DMG 使用 Apple Development 签名，未经过 Apple 公证。

DMG 为 5,505,873 字节，SHA-256 为 `42a5a8c1a26aed2196d85f0fea82d2b528f45affc9eb8abfd52e014e262d4dab`。在下载目录运行 `shasum -a 256 -c SHA256SUMS` 可同时核对镜像和同名校验文件。[正式发布页](https://github.com/m0nkee/notescopilot/releases/tag/v2.22.0) · [arm64 DMG](https://github.com/m0nkee/notescopilot/releases/download/v2.22.0/NotesCopilot-2.22.0-arm64.dmg) · [SHA256SUMS](https://github.com/m0nkee/notescopilot/releases/download/v2.22.0/SHA256SUMS)

## 功能与使用边界

- 写作工具、F 追问、主面板和已接通的扩展读取同一份本机加密 SQLite 库。选择时默认零条，最多手选两条。发送前核对短句全文、任务材料和目标。远端模型会在确认后收到本次已选材料。手改后的私人上一稿可以再次附用，但需单独确认。相关答复可在当前会话回看，普通历史不会存档或自动重放它们。
- Notes 正文命令先确认，再用已核对的原笔记位置取材。独立结果、失败重试和恢复与主面板历史隔离。正文 `/stop` 只停止当前笔记的独立命令与模板。合成回环复现了原光标恢复时的迟到响应，确认后续 AI 槽不再发送，结果也不会迟到写回。
- 多槽 AI 模板对每个槽检查本次许可。失败重试只列出实际待发槽，允许重新选短句。普通模板确认后只把短句写到本机正文末尾。浏览器原生字段仍需已有连接和站点授权。[详细用法](../USAGE.md#copilot-共用本机记忆)
- 从 v2.20.0 等旧封存格式升级时，首次主动打开并读取旧记忆库会迁移到 SQLite，即使只查看。测试覆盖迁移中断、旧库版本门禁及临时钥匙串访问。迁移后的库无法由旧版直接读写，回滚应用不会回滚数据库格式。v2.21.0 已经使用 SQLite。[SQLite 迁移说明](local-memory-sqlite.md)

## 架构与使用场景

[![NotesCopilot v2.22.0 共用本机记忆架构图](https://raw.githubusercontent.com/m0nkee/notescopilot/9d20abfb070bef52de9c1d1f714d81666c20f404/docs/architecture/v2.22.0/notescopilot-v2.22.0.png)](https://raw.githubusercontent.com/m0nkee/notescopilot/9d20abfb070bef52de9c1d1f714d81666c20f404/docs/architecture/v2.22.0/notescopilot-v2.22.0.png)

[各场景的使用入口](https://github.com/m0nkee/notescopilot/blob/9d20abfb070bef52de9c1d1f714d81666c20f404/docs/architecture/v2.22.0/README.md#从哪里打开) · [验证场景表](https://github.com/m0nkee/notescopilot/blob/9d20abfb070bef52de9c1d1f714d81666c20f404/docs/architecture/v2.22.0/README.md#验证场景) · [下载离线交互图（ZIP）](https://github.com/m0nkee/notescopilot/blob/9d20abfb070bef52de9c1d1f714d81666c20f404/docs/architecture/v2.22.0/notescopilot-v2.22.0-offline.zip?raw=true)

离线版解压后可用浏览器打开 HTML 查看架构和使用入口。

## 本地验收

- 最终提交的隔离合成回环捕获 37 条请求，重定向目标收到零条。另一个自建可见窗口夹具捕获 4 条请求，验证主面板和 F 都能在明确选择后使用手改上一稿。独立复验另覆盖 134 条合成回环请求，包括同一笔记的 `/stop`、模板并发和独立 Notes 结果与主面板历史隔离。
- 在自建原生前台窗口中通过 71 项追问回归，覆盖原生滚动、预览、重开、手改、复制及 Safari 320×180 点结果视口。部分选择与修改通过生产模型的夹具入口触发。此轮未验系统 Services 菜单注册、真实 Notes 库、外部浏览器的跨进程焦点移交或实体键鼠。
- 正式包以只读方式挂载。核对镜像和内层签名、arm64、版本与构建号，盘内 App 与签名交付 App 逐文件一致。v2.21.0 原更新器对照正式旧包接受此候选。阻塞启动回执的回滚验证也使用相同的 v2.22.0 签名包，确认旧版恢复启动并可读写旧 SQLite 记录。
- 独立标识的 Apple Development 签名夹具另行通过真实 LaunchServices 启动和回滚。正式产品标识的升级重启使用隔离启动适配器。二者均未涉及个人安装或个人数据。

## 公开后复验

- 匿名查询 GitHub Latest 返回稳定版 v2.22.0。从公开地址匿名下载 DMG、同名 `.sha256` 和 `SHA256SUMS`，三个文件都与签名交付件逐字节一致。公开下载的镜像只读挂载后重新通过签名、arm64、版本和构建号检查。
- 用 v2.21.0 标签 `379dcdf8d10dbba204114eee07fa3ee1cd953624` 的原版更新器源码实际走公开发现和下载，核验摘要后由旧助手完成签名验证与替换。隔离启动适配器拉起原样签名的 v2.22.0 build 38，窗口读取了来自隔离偏好的非默认模型配置。旧 SQLite、迁移标记、偏好和备份保持逐字节一致。原版及新版存储源码均能读取记录顺序和修订。验收挂载和自建升级进程均已清理。
