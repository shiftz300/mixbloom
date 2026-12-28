#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
config=${1:-release}
swift build -c "$config" --product MixBloom
bin="$(swift build -c "$config" --show-bin-path)"
app="${BUILD_DESTINATION:-$PWD/dist}/MixBloom.app"
mkdir -p "$app/Contents/"{MacOS,Resources}
install -m 755 "$bin/MixBloom" "$app/Contents/MacOS/MixBloom"
cp Resources/Info.plist "$app/Contents/"
if [[ ! -e .build/MixBloomLight.icns || ! -e .build/MixBloomDark.icns ||
      scripts/Icon.swift -nt .build/MixBloomDark.icns || Resources/Icon/Mark.png -nt .build/MixBloomDark.icns ]]; then
    swift scripts/Icon.swift
    for style in Light Dark; do
        iconutil -c icns ".build/MixBloom${style}.iconset" -o ".build/MixBloom${style}.icns"
    done
fi
cp .build/MixBloomDark.icns "$app/Contents/Resources/MixBloom.icns"
cp .build/MixBloomLight.icns LICENSE NOTICE "$app/Contents/Resources/"
scripts/bluetooth.sh --build-only
mkdir -p "$app/Contents/Helpers"
ditto .build/CodecProbe.app "$app/Contents/Helpers/CodecProbe.app"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign "${CODE_SIGN_IDENTITY:--}" --identifier com.shiftz300.MixBloom "$app"
codesign --verify --strict "$app"
echo "$app"
