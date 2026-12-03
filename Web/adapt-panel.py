from pathlib import Path
import sys

panel = Path(sys.argv[1])
source = panel.read_text()
source = source.replace(
    "const connected = value.integrations?.[agent]?.status === 'connected'\n"
    "        status.textContent = name + '：' + (connected ? '已连接' : '等待连接')",
    "const connection = value.integrations?.[agent]?.status\n"
    "        const names = {connected:'已连接', waiting:'等待连接', launchOnly:'可启动', unavailable:'未安装',\n"
    "          disabled:'联动已关闭', restartRequired:'退出后从此处启动', nodeRequired:'需要 Node.js'}\n"
    "        status.textContent = name + '：' + (names[connection] || '等待连接')"
)
source = source.replace("const toggles = agents.map", "const toggles = agents.filter(([agent]) => agent !== 'workbuddy').map")
source = source.replace("[['themeEnabled', '启用主题'], ...toggles,", "[...toggles,")
panel.write_text(source)

main = panel.parent.parent / "main.js"
source = main.read_text()
needle = "        showBubble: showBubble,"
if source.count(needle) != 1:
    raise ValueError("Could not locate the desktop pet actions")
main.write_text(source.replace(needle, needle + "\n        showQuota: bubbleApi.showQuota,"))
