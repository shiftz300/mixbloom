#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
upstream=.build/bb
revision=c68eb01f6897453fb66394047ad6603f4c8a33e8
if [[ ! -d "$upstream" ]]; then
    git clone --depth=1 --branch v1.1.3 https://github.com/Ryan83602/bluebloom-lhdc.git "$upstream"
fi
[[ "$(git -C "$upstream" rev-parse HEAD)" == "$revision" ]]
ldac="$upstream/third_party/libldac"
v5="$upstream/third_party/liblhdcv5"
dir=.build/CodecProbe.app/Contents
mkdir -p "$dir/MacOS" "$dir/Resources"
clang -mmacosx-version-min=14.2 -O2 -ffp-contract=off -fwrapv -fobjc-arc -framework Foundation -framework IOBluetooth \
    -I"$ldac" -I"$ldac/inc" -I"$ldac/abr/inc" -I"$v5/include" \
    "$ldac"/{src/ldaclib.c,src/ldacBT.c,abr/src/ldacBT_abr.c,ldac_a2dp.c} \
    "$v5"/src/*.c Experiments/Bluetooth/Probe.m -o "$dir/MacOS/CodecProbe"
for library in libldac liblhdcv5; do
    mkdir -p "$dir/Resources/$library"
    cp "$upstream/third_party/$library/"{LICENSE,NOTICE,VERSION} "$dir/Resources/$library/"
done
cp "$upstream/LICENSE" "$dir/Resources/BlueBloom-LICENSE"
cat > "$dir/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CodecProbe</string>
<key>CFBundleIdentifier</key><string>com.shiftz300.MixBloom.CodecProbe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSBluetoothAlwaysUsageDescription</key><string>仅对指定的已连接耳机验证蓝牙编码和静音传输。</string>
</dict></plist>
PLIST
codesign --force --sign "${CODE_SIGN_IDENTITY:--}" .build/CodecProbe.app
if [[ "${1:-}" == --build-only ]]; then exit 0; fi
"$dir/MacOS/CodecProbe" "$@"
