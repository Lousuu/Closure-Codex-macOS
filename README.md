# 可露希尔桌宠 macOS 版

独立运行的 macOS 桌宠，沿用 Closure-Codex 的动画、音效、配音和设置界面，使用 AppKit 和 WebKit 显示透明悬浮窗。

## 构建

需要 macOS 15.4 或更新版本、Xcode 命令行工具和 Python 3。

```sh
./build.sh
open 'dist/Closure Companion.app'
```

构建脚本会下载指定版本的上游项目，供本地构建使用。游戏素材归原权利人所有，来源和许可随应用附带。请参阅[上游授权声明](https://github.com/OndoP3901/Closure-Codex/blob/bd79643d2452e17acd9ed3f13c1e58cafa3d8b40/THIRD-PARTY-NOTICES.md)。

## 使用

- 左键点击触发互动，拖动调整位置，右键打开设置。
- 中键查看 Codex 额度、积分和当前会话 Token。触控板用户可从菜单栏的爪印菜单打开同一个气泡。
- 设置中可选择中文、日语、英语或韩语配音，试听和编排语音，也可调整大小、透明度、帧率、音量和气泡。菜单栏还可显隐桌宠和复制 Codex 深色配色。
- 「立绘大小」以脚下中心为锚点。靠近屏幕边缘时会限制位置，让角色保持在屏幕内。「基础字号」设定 100% 时的字号，「气泡大小」等比缩放文字和外框，并实时预览。
- Codex 联动使用本地会话记录，额度通过本机 Codex App Server 查询。安装在标准位置的 Codex 桌面版和命令行可直接使用。审批和异常提示取决于客户端是否写入相应事件。
- DSH 和 Antigravity 支持任务联动。中键气泡可显示 DSH 官方钱包和 Antigravity 所选模型的额度，具体字段取决于客户端登录状态和账号。
- 首次连接 DSH 或 Antigravity 时，若客户端已经打开，先用 `⌘Q` 正常退出，再从桌宠右键菜单点其旁边的「启动」。菜单显示「已连接」后即可联动。连接使用客户端的本地进程管道，运行助手需要 Node.js 22 或更新版本。桌宠也可使用标准安装位置的 DSH 自带 Node.js。
- WorkBuddy 提供启动入口。Codex 配色可按应用的主题导入方式使用。

## 随 Codex 启动

构建后运行下面的命令。以后打开 Codex 客户端时，桌宠会一起启动；桌宠已经在运行时会沿用现有进程。

```sh
./follow-codex.sh enable
```

如果桌宠已移到其他位置，把 `.app` 的路径加在 `enable` 后面。可用 `./follow-codex.sh status` 查看状态，或用 `./follow-codex.sh disable` 停用。若已开启桌宠自己的「开机自启」，可在桌宠设置里将其关闭，让桌宠在启动 Codex 时再运行。

## 验证

```sh
app='dist/Closure Companion.app/Contents/MacOS/ClosureCompanion'
"$app" --smoke
"$app" --smoke-canvas
"$app" --probe-activity
"$app" --probe-quota
# 已登录 Codex 并有近期对话时可验证完整的数据通路
"$app" --smoke-live
mkdir -p .build
xcrun swiftc Sources/Codex.swift Sources/Quota.swift Tests/CodexActivityTests.swift -o .build/activity-tests
.build/activity-tests
```
