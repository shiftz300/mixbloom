# MixBloom

Control per-app volume and switch audio inputs and outputs from the macOS menu bar.

**No extra audio driver or virtual audio cable is required.** MixBloom uses Core Audio process taps and public Bluetooth APIs.

- Right-click an app to enable **Bypass**. Volume, mute, and bypass settings persist across restarts.
- Choose **LHDC V5** or **LDAC** from a compatible headset’s menu. Both codecs are experimental.

Per-app mixing requires system audio recording permission. MixBloom never saves audio. Quitting or enabling Bypass can unmute apps.

## Build

Requires macOS 14.2+, Swift 6, and Xcode Command Line Tools.

```sh
scripts/build.sh
open dist/MixBloom.app
swift run Checks
```

## Credits

- [FineTune](https://github.com/ronitsingh10/FineTune) inspired the per-app mixer.
- [Blue Bloom](https://github.com/Ryan83602/bluebloom-lhdc) informed the Bluetooth implementation. The build fetches the LHDC V5 and LDAC encoder sources from its repository.

[Architecture (Chinese)](docs/architecture.md) · [Apache 2.0](LICENSE)
