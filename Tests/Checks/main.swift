import Foundation
import CoreAudio
import BloomCore
import GainRT

if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--test-device" {
    let inventory = Inventory()
    let matches = inventory.outputs.filter { $0.name == CommandLine.arguments[2] }
    guard matches.count == 1, let d = matches.first, d.supportsReopenTest,
          !inventory.inputs.contains(where: { $0.id == d.id }) else { exit(2) }
    print(d.id)
    print(d.uid)
    print(Int(d.sampleRate))
    exit(0)
}

if CommandLine.arguments.contains("--loopback-uid") {
    guard let device = Inventory().outputs.first(where: { $0.name == "BlackHole 2ch" && $0.symbol == "waveform" }) else { exit(1) }
    print(device.uid)
    exit(0)
}

func check(_ ok: @autoclosure () -> Bool, _ name: String) {
    if !ok() { fatalError("FAIL: " + name) }
    print("PASS " + name)
}

let suite = "MixBloom-check-" + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
var safari = Rule()
var live = Rule()
let route = Route(device: 31, uid: "test", stream: 501, rate: 96000, processes: [21, 19])
check(Plan(safari, route) == nil, "unity playback needs no tap")
safari.volume = 0.4
live.volume = 0.2
live.bypass = true
let original = Plan(safari, route)
check(original?.route.processes == [19, 21], "process order stable")
check(Plan(live, route, redirect: true) == nil, "Bypass always wins over Bluetooth")
check(Plan(Rule(), route, redirect: true)?.gain == 1, "redirect without attenuation")
check(Plan(live, route) == nil && original?.gain == 0.4, "same-device bypass and attenuation")
safari.muted = true
check(Plan(safari, route)?.gain == 0, "mute")
Preferences.save(["live": live, "browser": safari], to: defaults)
let restored = Preferences.load(defaults)
check(restored["live"] == live && restored["browser"] == safari, "persisted bypass and mute")
live.bypass = false
check(Plan(live, route)?.gain == 0.2, "preserve gain on unbypass")
check(Plan(safari, nil) == nil, "incompatible route")
safari.muted = false
check(Plan(safari, route) == original, "automatic gain recovery")

func renderChecks(_ hz: Double) {
    let n = Int(hz / 100)
    var samples = (0..<2*n).map { $0.isMultiple(of: 2) ? Float(0.5) : -0.25 }
    var output = [Float](repeating: -1, count: 2*n)
    let gain = MBGainCreate(0.4, hz)!
    defer { MBGainFree(gain) }
    samples.withUnsafeMutableBytes { src in
        output.withUnsafeMutableBytes { dst in
            var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2,
                mDataByteSize: UInt32(src.count), mData: src.baseAddress))
            var out = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2,
                mDataByteSize: UInt32(dst.count), mData: dst.baseAddress))
            let pcm = dst.bindMemory(to: Float.self)
            check(MBGainRender(gain, &input, &out) && pcm[0] == 0.2 && pcm[1] == -0.1, "stereo gain @ \(hz)")
            MBGainSet(gain, 0)
            check(MBGainRender(gain, &input, &out) && pcm[0] < 0.2 && pcm[0] > 0 &&
                  pcm.suffix(n).allSatisfy { $0 == 0 }, "ramp to mute")
            MBGainSet(gain, 2)
            check(MBGainRender(gain, &input, &out) && pcm[2*n-2] == 0.5, "no boost")
            check(MBGainRedirect(gain, true) && MBGainRender(gain, &input, &out) &&
                  pcm.allSatisfy { $0 == 0 }, "redirect without local echo")
            var packed = [UInt8](repeating: 0, count: n * 6)
            check(MBGainReadPCM24(gain, &packed, UInt32(n)) == n &&
                  Array(packed.prefix(6)) == [0, 0, 64, 0, 0, 224], "packed stereo PCM24 little-endian")
            let other = MBGainCreate(0.5, hz)!
            defer { MBGainFree(other) }
            var mix = [Float](repeating: 0, count: 2*n)
            check(MBGainRender(gain, &input, &out) && MBGainRedirect(other, true) &&
                  MBGainRender(other, &input, &out) && MBGainMix(other, &mix, UInt32(n)) == 0 &&
                  MBGainMix(gain, &mix, UInt32(n)) == 0 && mix.allSatisfy { $0 == 0 },
                  "prime direct Bluetooth once without consuming the first callback")
            check(MBGainMix(other, &mix, UInt32(n)) == n &&
                  MBGainMix(gain, &mix, UInt32(n)) == n && mix[0] == 0.75 && mix[1] == -0.375,
                  "mix two apps once at their independent levels")
            MBPackPCM24(mix, &packed, UInt32(n), 0.5)
            check(Array(packed.prefix(6)) == [0, 0, 48, 0, 0, 232], "headset master volume")
            MBPackPCM24(mix, &packed, UInt32(n), 0)
            check(packed.allSatisfy { $0 == 0 }, "headset master mute")
            // A 10 ms callback occasionally arrives one period late, then
            // two arrive together. Pull in 5 ms ticks including 220/221.
            MBGainDiscard(other)
            var delivered = 0
            for period in 0..<500 {
                let callbacks = period % 31 == 10 ? 0 : (period % 31 == 11 ? 2 : 1)
                for _ in 0..<callbacks { precondition(MBGainRender(other, &input, &out)) }
                for frames in [n / 2, n - n / 2] {
                    let read = MBGainMix(other, &mix, UInt32(frames))
                    precondition(read == (period == 0 ? 0 : frames))
                    delivered += Int(read)
                }
            }
            check(delivered == 499*n && !MBGainOverflowed(other), "absorb late callbacks without gaps @ \(hz)")
            for _ in 0..<6 { _ = MBGainRender(gain, &input, &out) }
            check(MBGainReadPCM24(gain, &packed, UInt32(n)) == n &&
                  MBGainReadPCM24(gain, &packed, UInt32(n)) == 0, "trim old PCM but retain the latest tap callback")
            for _ in 0..<40 { _ = MBGainRender(gain, &input, &out) }
            check(MBGainOverflowed(gain) && pcm.allSatisfy { $0 == 0 }, "overflow cannot leak audio to local output")
            check(MBGainReadPCM24(gain, &packed, UInt32(n)) == 0 && !MBGainOverflowed(gain) &&
                  MBGainRender(gain, &input, &out) && pcm[0] == 0 &&
                  MBGainReadPCM24(gain, &packed, UInt32(n)) == n, "resume fresh PCM without restarting the tap")
            check(MBGainRedirect(gain, true) && MBGainReadPCM24(gain, &packed, UInt32(n)) == 0,
                  "no queued audio after restarting stream")
            _ = MBGainRedirect(gain, false)
            check(MBGainRender(gain, &input, &out) && pcm[0] == 0.5, "explicit detach restores local audio")
            input.mBuffers.mDataByteSize -= 8
            check(!MBGainRender(gain, &input, &out) && MBGainFaulted(gain) &&
                  pcm.allSatisfy { $0 == 0 }, "reject mismatched frames and clear output")
        }
    }
}
for hz in [44100.0, 48000, 96000] { renderChecks(hz) }

let current = Inventory()
for device in current.outputs {
    print(device.selected ? "*" : "-", device.name, device.volume.map { String($0) } ?? "fixed", device.symbol)
}
print("Active applications:", current.apps.count, "Eligible:", current.apps.filter { $0.route != nil }.count)
check(Set(current.outputs.map(\.uid)).count == current.outputs.count, "unique device UIDs")
check(current.outputs.filter(\.selected).count <= 1, "single default output")
check(current.outputs.allSatisfy { !$0.uid.hasPrefix("org.mixbloom.tap.") }, "no internal outputs")

for (level, mute, icon) in [(nil as Float?, false, "speaker.wave.3.fill"),
                           (0, false, "speaker.slash.fill"), (1, true, "speaker.slash.fill"),
                           (0.2, false, "speaker.wave.1.fill"), (0.6, false, "speaker.wave.2.fill"),
                           (1, false, "speaker.wave.3.fill")] {
    check(SpeakerSymbol.name(volume: level, muted: mute) == icon, "menu bar \(icon)")
}

check(current.inputs.filter(\.selected).count <= 1, "single default input")
check(current.inputs.allSatisfy(\.isInput) && !current.outputs.contains(where: \.isInput), "separate input and output controls")
print("Inputs:", current.inputs.map { $0.name })
check(Set((1...17).map { CodecProbe.failure(Int32($0)) }).count == 17, "distinct codec and channel failures")
var switching = BluetoothSwitch()
check(switching.connected(["a"], enabled: true) == nil, "no device switch on launch")
check(switching.connected(["a", "b"], enabled: false) == nil, "auto selection opt-in")
check(switching.connected(["a", "b"], enabled: true) == nil, "no switch on preference change")
check(switching.connected(["b","c"], enabled: true) == "c", "only newly connected headset")
check(switching.connected(["c"], enabled: true) == nil, "no change on disconnect")
var profile = CodecProfile()
check(profile.bitrate == 0, "New LHDC profiles use adaptive quality")
profile.bitrate = 1000
profile.rate = 44100
check(profile.bitrate == 900, "V5 packet size cap")
var pairedProfile = profile
pairedProfile.bitrate = 480
pairedProfile.save(defaults)
check(CodecProfile.load(defaults).arguments == ["v5","44100","480"], "persist LHDC two-frame tier")
profile.codec = .ldac
profile.bitrate = 990
profile.rate = 88200
check(profile.arguments == ["ldac","88200","909"], "LDAC quality follows sample rate")
profile.save(defaults)
var saved = CodecProfile.load(defaults)
check(saved == profile, "codec persistence")
saved.codec = .v5
check(saved.arguments == ["v5","44100","900"], "independent codec preferences")
var perDevice = CodecProfiles(defaults)
perDevice["A"].codec = .v5
perDevice["A"].bitrate = 400
perDevice["B"].rate = 48000
perDevice["B"].bitrate = 660
let reloaded = CodecProfiles(defaults)
check(reloaded["A"].arguments == ["v5","44100","400"] &&
      reloaded["B"].arguments == ["ldac","48000","660"], "independent headset presets survive restart")
check(reloaded["C"] == profile && reloaded[""] == profile, "unsaved headset inherits previous settings")

var remembered = HeadsetMemory(defaults)
check(remembered.resumeProfile(for: "A", preset: reloaded["A"]) == nil, "presets alone never opt in to direct playback")
check(remembered.directLevel(for: "A", native: 0.5, muted: false).volume == 0.5625 &&
      remembered.directLevel(for: "B", native: 0, muted: true) == .init(volume: 0, muted: true) &&
      remembered.directLevel(for: "C", native: 1, muted: false).volume == 1, "one initial step, preserving zero and full scale")
let quiet = HeadsetMemory.Level(volume: 0.1193731, muted: false)
let silent = HeadsetMemory.Level(volume: 0, muted: true)
remembered.confirmed(.v5, level: quiet, for: "A")
remembered.confirmed(.ldac, level: silent, for: "B")
remembered.rememberSystem(.init(volume: 0.25, muted: false), for: "A")
remembered.confirmed(.ldac, level: .init(volume: 1.1, muted: false), for: "A")
let restoredHeadsets = HeadsetMemory(defaults)
var unconfirmed = reloaded["A"]
unconfirmed.codec = .ldac
check(restoredHeadsets.resumeProfile(for: "A", preset: unconfirmed)?.arguments == ["v5","44100","400"] &&
      restoredHeadsets.resumeProfile(for: "B", preset: reloaded["B"])?.arguments == ["ldac","48000","660"],
      "restore the last confirmed codec per headset, independent of edited presets")
check(restoredHeadsets.directLevel(for: "A", native: 0.9, muted: true) == quiet &&
      restoredHeadsets.directLevel(for: "B", native: 1, muted: false) == silent,
      "saved volume and mute survive restart without adding gain again")
remembered.useSystem(for: "A")
let systemOnly = HeadsetMemory(defaults)
check(systemOnly.resumeProfile(for: "A", preset: profile) == nil &&
      systemOnly.systemLevel(for: "A")?.volume == 0.25 &&
      systemOnly.directLevel(for: "A", native: 0.25, muted: false) == quiet,
      "returning to system keeps native and direct levels separate")
var reconnect = BluetoothSwitch()
check(reconnect.connected(["A"], enabled: true, resumeKnown: true) == "A" &&
      reconnect.connected(["A"], enabled: true, resumeKnown: true) == nil &&
      reconnect.connected([], enabled: false) == nil &&
      reconnect.connected(["A"], enabled: true) == "A" &&
      reconnect.connected(["A","B","C"], enabled: true) == nil,
      "one restore per headset appearance, no duplicate or ambiguous restores")

let batteryData = Data(#"""
{"SPBluetoothDataType":[{"device_connected":[
  {"Pair":{"device_address":"01-23-45-67-89-AB","device_batteryLevelMain":"100%"}},
  {"Pair":{"device_address":"01-23-45-67-89-CD","device_batteryLevelLeft":"20%","device_batteryLevelRight":"65%","device_batteryLevelCase":"90%"}},
  {"Invalid":{"device_batteryLevelMain":"101%"}},
  {"Empty":{"device_batteryLevelMain":0}}],
  "device_not_connected":[{"Offline":{"device_batteryLevelMain":"60%"}}]}]}
"""#.utf8)
let batteries = HeadsetBattery.parse(batteryData)
check(batteries.count == 3 && HeadsetBattery.parse(Data()).isEmpty, "connected batteries only, reject invalid levels")
check(HeadsetBattery.match(batteries, uid: "01:23:45:67:89:ab:output", name: "Renamed")?.percent == 100,
      "match headset battery by address across renames")
let earbuds = HeadsetBattery.match(batteries, uid: "01-23-45-67-89-CD:output", name: "Pair")
check(earbuds?.percent == 20 && earbuds?.detail.contains("90%") == true, "lower earbud charge and case detail")
check(HeadsetBattery.match(batteries, uid: "unknown", name: "Pair") == nil &&
      HeadsetBattery.match(batteries, uid: "unknown", name: "Empty")?.percent == 0,
      "hide ambiguous levels and preserve zero")
let linkReport = "AoS 1, BtRt 224 Kbps, Codc AAC-LC, Freq ISM2.4, DvNm 'Pair', JtBf 150 ms"
let link = SystemCodec.parse(linkReport, device: "Pair")
check(link?.name == "AAC-LC" && link?.kbps == 224, "active headset codec and bitrate")
check(SystemCodec.parse(linkReport, device: "Other") == nil &&
      SystemCodec.parse(linkReport + "}, {" + linkReport, device: "Pair") == nil,
      "ignore mismatched and ambiguous headset reports")
check([("AoS 1", "AoS 0"), ("224", "0"), ("AAC-LC", "Unknown")].allSatisfy { key, value in
    SystemCodec.parse(linkReport.replacingOccurrences(of: key, with: value), device: "Pair") == nil
}, "hide idle or unknown codec reports")
if CommandLine.arguments.contains("--profiles") {
    let url = URL(fileURLWithPath: "dist/MixBloom.app/Contents/Helpers/CodecProbe.app/Contents/MacOS/CodecProbe")
    var count = 0
    for codec in CodecProfile.Codec.allCases {
        profile.codec = codec
        for hz in codec.rates {
            profile.rate = hz
            for kbps in profile.bitrates {
                profile.bitrate = kbps
                let job = Process()
                job.executableURL = url
                job.arguments = ["--offline"] + profile.arguments
                job.standardOutput = FileHandle.nullDevice
                try job.run()
                job.waitUntilExit()
                precondition(job.terminationStatus == 0, "Failed \(profile.arguments)")
                count += 1
            }
        }
    }
    print("PASS \(count) bundled encoder profiles")
}
