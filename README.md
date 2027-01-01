# MixBloom

Control per-app volume and switch audio inputs and outputs from the macOS menu bar.

[Download the latest release](https://github.com/shiftz300/mixbloom/releases/latest) for Apple silicon. Builds are ad-hoc signed and unnotarized.

**No extra audio driver or virtual audio cable is required.** MixBloom uses Core Audio process taps.

- Right-click an app to enable **Bypass**. Volume, mute, and bypass settings persist across restarts.
- Choose **LHDC V5** or **LDAC** from a compatible headset’s menu. Both are experimental and prefer a private macOS Classic Bluetooth socket, with an IOBluetooth fallback.
- MixBloom remembers each headset’s volume and last active codec. Choose **System** to keep using macOS audio on reconnect.

On first launch, macOS asks for system audio recording and Bluetooth access. Volume keys stay under macOS control. MixBloom never saves audio. Quitting or enabling Bypass can unmute apps.

## Build

Requires macOS 14.2+, Swift 6, and Xcode Command Line Tools.

```sh
scripts/build.sh
open dist/MixBloom.app
swift run -c release Checks --profiles
```

Each push to `main` tags the next patch and publishes a ZIP and SHA-256 checksum. Push a `vX.Y.Z` tag to select a version explicitly.

## Credits

- [FineTune](https://github.com/ronitsingh10/FineTune) inspired the per-app mixer.
- [Blue Bloom](https://github.com/Ryan83602/bluebloom-lhdc) informed the Bluetooth implementation. The build fetches the LHDC V5 and LDAC encoder sources from its repository.

[Apache 2.0](LICENSE)
