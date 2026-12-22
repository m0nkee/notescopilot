# Safari 网页字段写作适配

Safari 扩展的编译目标为 Apple Silicon 和 macOS 14，普通应用仍以 macOS 13 为最低版本。Safari 工具栏授权当前 HTTP(S) 顶层页面；用户在聚焦的普通输入框或 textarea 按 `Control–Shift–E` 启用该字段后，按 `Control–Shift–U` 打开 NotesCopilot 写作工具面板。扩展不包含自动校对或本地校对模型，也不拦截原生 `Tab` 键。

关闭应用、离开受支持的浏览器、文档切换、输入法组词或字段授权失效都会使会话结束。浏览器端在写入前复核原文、选区、焦点、输入法和权限，并使用浏览器原生编辑命令提交，支持一步原生撤销。

## 构建

```sh
bash tools/safari-field/build-macos.sh /path/to/new-safari-output
```

默认产物为 ad hoc 签名，仅用于验证编译、包结构、资源与权能；实际加载需要同一团队签名并授权的 App Group（`NC_SAFARI_SIGNING_IDENTITY`、`NC_SAFARI_APP_GROUP`、`NC_SAFARI_BUNDLE_ID`）。

## 隔离夹具验证

```sh
node --test tests/safari-field/worker-test.mjs
bash tests/safari-field/run-webkit.sh /path/to/new-evidence
node tests/safari-field/run-writing.mjs /path/to/new-evidence/Fixture.app/Contents/MacOS/NotesCopilot /path/to/new-writing-evidence
```
