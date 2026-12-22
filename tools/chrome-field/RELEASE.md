# Chrome 网页字段发行和撤销

当前源树没有经公开发行记录核实的 Chrome 应用商店扩展 ID。NotesCopilot 设置中的「Chrome 网页字段」会显示发行未就绪，直接运行 Native Messaging 入口也会拒绝连接。

## 普通用户

1. 将 NotesCopilot 拷贝到本机可写入的应用程序目录并打开，在「设置 → 斜杠与文本扩展 → Chrome 网页字段」打开商店页面安装扩展。
2. 回到设置，点击「启用 Chrome 连接」。
3. 在目标网页点击扩展工具栏按钮，在普通输入框按 `Control–Shift–E` 启用该字段，再按 `Control–Shift–U` 打开写作工具。
4. 更新或移动 NotesCopilot 后，在设置里选择「修复 Chrome 连接」。删除应用前先点击「撤销 Chrome 连接」，扩展可在 Chrome 中另行移除。

故障诊断可直接调用同一 App 的可执行文件：

```sh
/Applications/NotesCopilot.app/Contents/MacOS/NotesCopilot --chrome-field-connection-status
/Applications/NotesCopilot.app/Contents/MacOS/NotesCopilot --chrome-field-disconnect
```

## 宿主注册与权限

- 仅在显式启用或修复时写入当前用户的 `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/com.notescopilot.chrome_field.json`。
- 扩展仅申请 `activeTab`、`scripting`、`nativeMessaging`，无常驻站点访问或网络权限；只服务于用户显式按 `Control–Shift–U` 触发的手动写作，不执行后台校对，不加载本地校对模型。

## Web Store 上传候选文件与隔离复跑

```sh
python3 scripts/package-chrome-field.py build/NotesCopilot-Chrome-Web-Store.zip
python3 scripts/package-chrome-field.py --verify build/NotesCopilot-Chrome-Web-Store.zip
scripts/check-chrome-field-release.sh \
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' \
  "$PWD/build/chrome-release-check"
```
