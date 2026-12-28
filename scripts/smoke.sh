#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product Checks
scripts/build.sh debug
dir=.build/SilentSource.app/Contents
mkdir -p "$dir/MacOS"
clang -O2 Tests/SilentSource.c -framework CoreFoundation -framework AudioToolbox -o "$dir/MacOS/SilentSource"
cat > "$dir/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>SilentSource</string>
<key>CFBundleIdentifier</key><string>com.shiftz300.MixBloom.SilentSource</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - .build/SilentSource.app
peer=.build/BypassPeer.app/Contents
mkdir -p "$peer/MacOS"
sed 's/SilentSource/BypassPeer/g' "$dir/Info.plist" >"$peer/Info.plist"
cp "$dir/MacOS/SilentSource" "$peer/MacOS/BypassPeer"
codesign --force --sign - .build/BypassPeer.app
uid="$(.build/debug/Checks --loopback-uid)"
test -n "$uid"
"$dir/MacOS/SilentSource" "$uid" &
source_pid=$!
trap 'kill "$source_pid" 2>/dev/null || true' EXIT
sleep 1
kill -0 "$source_pid"
dist/MixBloom.app/Contents/MacOS/MixBloom --check-loopback "$source_pid"
