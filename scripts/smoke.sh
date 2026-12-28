#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product Checks
export BUILD_DESTINATION="$PWD/.build/integration"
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
if [[ $# == 3 && "$1" == --menu && ( "$3" == ldac || "$3" == v5 ) ]]; then
    exec "$BUILD_DESTINATION/MixBloom.app/Contents/MacOS/MixBloom" --check-codec-menu "$2" "$3" "$PWD/$dir/MacOS/SilentSource"
elif [[ $# == 3 && "$1" == --watch ]]; then
    .build/debug/Checks --test-device "$2" > .build/integration/device.txt
    { read -r id; read -r uid; read -r hz; } < .build/integration/device.txt
    rm -f .build/integration/stop-watch
    "$dir/MacOS/SilentSource" "$uid" "$hz" &
    source_pid=$!
    trap 'kill "$source_pid" 2>/dev/null || true' EXIT
    sleep 1
    "$BUILD_DESTINATION/MixBloom.app/Contents/MacOS/MixBloom" --watch-reopen "$source_pid" "$3"
    exit
elif [[ $# == 2 && "$1" == --device ]]; then
    .build/debug/Checks --test-device "$2" > .build/integration/device.txt
    { read -r id; read -r uid; read -r hz; } < .build/integration/device.txt
    clang -O2 Tests/DeviceReopen.c -framework CoreAudio -o "$peer/MacOS/BypassPeer"
    codesign --force --sign - .build/BypassPeer.app
    "$peer/MacOS/BypassPeer" "$id" baseline
    "$dir/MacOS/SilentSource" "$uid" "$hz" &
    source_pid=$!
    mode=--check-hardware
elif [[ $# == 0 ]]; then
    uid="$(.build/debug/Checks --loopback-uid)"
    test -n "$uid"
    "$dir/MacOS/SilentSource" "$uid" &
    source_pid=$!
    mode=--check-loopback
else
    echo "Usage: scripts/smoke.sh [--device output-name | --watch output-name bundle-id | --menu headset ldac|v5]" >&2
    exit 2
fi
trap 'kill "$source_pid" 2>/dev/null || true' EXIT
sleep 1
kill -0 "$source_pid"
"$BUILD_DESTINATION/MixBloom.app/Contents/MacOS/MixBloom" "$mode" "$source_pid"
