#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")" && pwd -P)"
label=org.closurecodex.companion.codex-launcher
companion_id=org.closurecodex.companion.macos
domain="gui/$(id -u)"
service="$domain/$label"
agents="$HOME/Library/LaunchAgents"
support="$HOME/Library/Application Support/Closure Companion"
plist="$agents/$label.plist"
monitor="$support/ClosureCodexLaunchMonitor"

loaded() {
    launchctl print "$service" >/dev/null 2>&1
}

enable() (
    local requested_app="$1"
    local app
    if ! app="$(cd "$requested_app" && pwd -P)"; then
        printf '%s\n' '找不到桌宠应用，请先运行 ./build.sh，或传入 .app 路径。' >&2
        return 1
    fi
    if [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)" != "$companion_id" ]]; then
        printf '%s\n' '提供的路径不是可露希尔桌宠应用。' >&2
        return 1
    fi

    mkdir -p "$agents" "$support"
    local staged
    staged="$(mktemp -d "${TMPDIR:-/tmp}/closure-follow-codex.XXXXXX")"
    trap 'rm -r -- "$staged"' EXIT

    xcrun swiftc -O -target "$(uname -m)-apple-macos15.4" \
        "$project/Tools/CodexLaunchMonitor.swift" -o "$staged/monitor"
    python3 - "$staged/agent.plist" "$label" "$monitor" "$companion_id" "$app" <<'PY'
import plistlib
import sys

output, label, monitor, companion_id, app = sys.argv[1:]
with open(output, "wb") as stream:
    plistlib.dump(
        {
            "Label": label,
            "ProgramArguments": [monitor, "com.openai.codex", companion_id, app],
            "RunAtLoad": True,
            "KeepAlive": True,
        },
        stream,
    )
PY
    plutil -lint -s "$staged/agent.plist"

    local had_monitor=false had_plist=false was_loaded=false
    if [[ -f "$monitor" ]]; then
        cp -p "$monitor" "$staged/previous-monitor"
        had_monitor=true
    fi
    if [[ -f "$plist" ]]; then
        cp -p "$plist" "$staged/previous.plist"
        had_plist=true
    fi
    if loaded; then
        launchctl bootout "$service"
        was_loaded=true
    fi

    if install -m 0755 "$staged/monitor" "$monitor" &&
        install -m 0644 "$staged/agent.plist" "$plist" &&
        launchctl bootstrap "$domain" "$plist"; then
        printf '%s\n' '已启用随 Codex 启动桌宠。'
        return
    fi

    if [[ "$had_monitor" == true ]]; then
        install -m 0755 "$staged/previous-monitor" "$monitor"
    else
        rm -f -- "$monitor"
    fi
    if [[ "$had_plist" == true ]]; then
        install -m 0644 "$staged/previous.plist" "$plist"
        if [[ "$was_loaded" == true ]]; then
            launchctl bootstrap "$domain" "$plist"
        fi
    else
        rm -f -- "$plist"
    fi
    printf '%s\n' '无法启用 Codex 启动联动。' >&2
    return 1
)

case "${1:-}" in
    enable)
        [[ $# -le 2 ]] || exit 64
        enable "${2:-$project/dist/Closure Companion.app}"
        ;;
    disable)
        [[ $# -eq 1 ]] || exit 64
        if loaded; then launchctl bootout "$service"; fi
        rm -f -- "$plist" "$monitor"
        printf '%s\n' '已停用随 Codex 启动桌宠。'
        ;;
    status)
        [[ $# -eq 1 ]] || exit 64
        if loaded; then
            printf '%s\n' '随 Codex 启动桌宠已启用。'
        elif [[ -f "$plist" ]]; then
            printf '%s\n' '随 Codex 启动桌宠已配置，后台服务尚未加载。'
        else
            printf '%s\n' '随 Codex 启动桌宠已停用。'
        fi
        ;;
    *)
        printf '%s\n' '用法：./follow-codex.sh enable [桌宠 .app 路径] | disable | status' >&2
        exit 64
        ;;
esac
