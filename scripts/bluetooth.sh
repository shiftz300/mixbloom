#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
upstream=.build/bb
revision=c68eb01f6897453fb66394047ad6603f4c8a33e8
if [[ ! -d "$upstream" ]]; then
    git clone --depth=1 --branch v1.1.3 https://github.com/Ryan83602/bluebloom-lhdc.git "$upstream"
fi
[[ "$(git -C "$upstream" rev-parse HEAD)" == "$revision" ]]
minimum="$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)"
bluetooth_minimum="$(sed -n 's/^common --macos_minimum_os=//p' "$upstream/.bazelrc")"
if [[ -z "$bluetooth_minimum" || "$(printf '%s\n' "$minimum" "$bluetooth_minimum" | sort -V | tail -1)" != "$minimum" ]]; then
    echo "MixBloom must target at least the Bluetooth backend's macOS minimum ($bluetooth_minimum)." >&2
    exit 1
fi
ldac="$upstream/third_party/libldac"
v5="$upstream/third_party/liblhdcv5"
dir=.build/CodecProbe.app/Contents
source_file=Sources/CodecProbe/Direct.m
binary="$dir/MacOS/CodecProbe"
if [[ "${1:-}" == --reconnect-test ]]; then
    source_file=Tests/HeadsetReconnect.m
    dir=.build/ReconnectTest.app/Contents
    binary="$dir/MacOS/CodecProbe"
    shift
elif [[ "${1:-}" == --check-transport ]]; then
    source_file=Tests/BluetoothProbe.m
    binary=.build/CheckBluetooth
fi
mkdir -p "$dir/MacOS" "$dir/Resources"
# Use the pinned LDAC wrapper's normal ABR controller, starting at HQ.
# Keep the upstream checkout untouched.
sed 's/quality == kLdacQualityABR ? LDACBT_EQMID_SQ : quality/quality == kLdacQualityABR ? LDACBT_EQMID_HQ : quality/' \
    "$ldac/ldac_a2dp.c" > .build/ldac_a2dp.c
grep -q 'quality == kLdacQualityABR ? LDACBT_EQMID_HQ : quality' .build/ldac_a2dp.c
clang -mmacosx-version-min="$minimum" -Werror=unguarded-availability -O2 -ffp-contract=off -fwrapv -fobjc-arc -framework Foundation -framework IOBluetooth -framework CoreAudio \
    -I"$ldac" -I"$ldac/inc" -I"$ldac/abr/inc" -I"$v5/include" \
    "$ldac"/{src/ldaclib.c,src/ldacBT.c,abr/src/ldacBT_abr.c} .build/ldac_a2dp.c \
    "$v5"/src/*.c "$source_file" -o "$binary"
if [[ "${1:-}" == --check-transport ]]; then exec "$binary"; fi
for library in libldac liblhdcv5; do
    mkdir -p "$dir/Resources/$library"
    cp "$upstream/third_party/$library/"{LICENSE,NOTICE,VERSION} "$dir/Resources/$library/"
done
cp "$upstream/LICENSE" "$dir/Resources/BlueBloom-LICENSE"
cat > "$dir/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CodecProbe</string>
<key>CFBundleIdentifier</key><string>com.shiftz300.MixBloom.CodecProbe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>$minimum</string>
<key>NSBluetoothAlwaysUsageDescription</key><string>连接所选耳机并通过 LHDC 或 LDAC 发送音频。</string>
</dict></plist>
PLIST
codesign --force --sign "${CODE_SIGN_IDENTITY:--}" "${dir%/Contents}"
if [[ "${1:-}" == --build-only ]]; then exit 0; fi
"$dir/MacOS/CodecProbe" "$@"
