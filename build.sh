#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

upstream_url=https://github.com/OndoP3901/Closure-Codex.git
upstream_revision=bd79643d2452e17acd9ed3f13c1e58cafa3d8b40
if [[ ! -d .upstream/.git ]]; then
    git init -q .upstream
    git -C .upstream remote add origin "$upstream_url"
fi
if [[ "$(git -C .upstream rev-parse HEAD 2>/dev/null || true)" != "$upstream_revision" ]]; then
    git -C .upstream fetch -q --depth 1 origin "$upstream_revision"
    git -C .upstream checkout -q --detach FETCH_HEAD
fi

app="$PWD/dist/Closure Companion.app"
contents="$app/Contents"
web="$contents/Resources/Web"
links="$contents/Resources/Links"
mkdir -p "$contents/MacOS" "$web/dsh-closure" "$links" .build
cp Web/index.html Web/host.js "$web/"
printf "{}" > "$web/dsh-closure/config"
cp .upstream/shared/companion/bridge.js "$web/cursor-bridge.js"
ditto .upstream/shared/companion/upstream/assets "$web/dsh-closure/assets"
patch -s -d "$web/dsh-closure/assets/src" -p1 < Web/appearance.patch
python3 Web/adapt-panel.py "$web/dsh-closure/assets/src/ui/panel.js"
cp .upstream/shared/companion/upstream/{LICENSE,NOTICE.md} "$web/dsh-closure/"
cp .upstream/THIRD-PARTY-NOTICES.md "$contents/Resources/"
cp .upstream/themes/codex/palette/closure-dark.txt "$contents/Resources/"
cp Tools/ExternalAgentBridge.cjs "$links/"
cp .upstream/themes/dsh/renderer.js "$links/dsh-renderer.js"
cp .upstream/shared/companion/{antigravity-tasks.js,antigravity-quota.js,linked-state.cjs,error-summary.cjs} "$links/"
cp Info.plist "$contents/"
xcrun swiftc -O -target "$(uname -m)-apple-macos15.4" -module-cache-path "$PWD/.build" Sources/*.swift \
    -o "$contents/MacOS/ClosureCompanion"
codesign --force --sign - "$app"
printf '%s\n' "$app"
