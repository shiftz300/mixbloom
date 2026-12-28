# MixBloom

Control per-app volume and switch audio inputs and outputs from the macOS menu bar. MixBloom uses AppKit, SwiftUI, and Core Audio. No extra driver is required.

Right-click an app and choose **Bypass** to leave its audio untouched while adjusting other apps on the same device. MixBloom remembers volume, mute, and bypass settings across restarts.

Per-app volume requires macOS system audio recording permission. MixBloom never saves audio. Quitting or enabling Bypass can restore sound to a muted app.

Use the sliders beside a Bluetooth headset to start **LDAC** or **LHDC V5**. MixBloom reconnects the headset and routes compatible apps on the default output at its native sample rate. Both codecs offer adaptive and fixed bitrates on the same link. Choose **系统** to return to macOS.

This experimental route uses public Bluetooth APIs. The headset must advertise the selected codec. Calls can prevent switching. Bypassed apps stay on the original output, and disconnecting can resume speaker playback.

## Build

MixBloom targets macOS 14.2+. Build with Swift 6 and the Xcode Command Line Tools. The first build fetches the codec test dependencies.

```sh
scripts/build.sh
open dist/MixBloom.app
swift run Checks
```

[Architecture (中文)](docs/architecture.md) · [Apache-2.0](LICENSE)
