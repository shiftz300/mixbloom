# MixBloom

Control per-app volume and switch audio inputs and outputs from the macOS menu bar. MixBloom uses AppKit, SwiftUI, and Core Audio. No extra driver is required.

Right-click an app and choose **Bypass** to leave its audio untouched while adjusting other apps on the same device. MixBloom remembers volume, mute, and bypass settings across restarts.

Per-app volume requires macOS system audio recording permission. MixBloom never saves audio. Quitting or enabling Bypass can restore sound to a muted app.

Bluetooth uses macOS by default. Experimental LHDC V5 and LDAC streaming is opt-in for one app at a time. Select a matching sample rate in Settings, then right-click the app to choose a connected headset. This requires an idle Bluetooth audio endpoint and has only been verified with an offline receiver. If the link fails, sound may return to the original output.

## Build

MixBloom targets macOS 14.2+. Build with Swift 6 and the Xcode Command Line Tools. The first build fetches the codec test dependencies.

```sh
scripts/build.sh
open dist/MixBloom.app
swift run Checks
```

[Architecture (中文)](docs/architecture.md) · [Apache-2.0](LICENSE)
