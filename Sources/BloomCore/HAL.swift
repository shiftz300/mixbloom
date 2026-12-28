import Foundation
import CoreAudio
import AudioToolbox
import AppKit

typealias ID = AudioObjectID
let system = ID(kAudioObjectSystemObject)
let global = kAudioObjectPropertyScopeGlobal
let input = kAudioObjectPropertyScopeInput
let output = kAudioObjectPropertyScopeOutput

struct Property: Hashable {
    let object: ID
    let selector: UInt32
    let scope: UInt32

    init(_ object: ID, _ selector: UInt32, _ scope: UInt32 = global) {
        self.object = object
        self.selector = selector
        self.scope = scope
    }

    var address: AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    var writable: Bool {
        var a = address
        var result = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(object, &a, &result) == noErr && result.boolValue
    }

    func read<T: BitwiseCopyable>(_ initial: T) -> T? {
        var a = address
        var size = UInt32(MemoryLayout<T>.size)
        var result = initial
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &result) == noErr,
              size == MemoryLayout<T>.size else { return nil }
        return result
    }

    var number: UInt32? { read(UInt32(0)) }

    var string: String? {
        var a = address
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: ref))
        guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &ref) == noErr,
              let value = ref?.takeRetainedValue() else { return nil }
        return value as String
    }

    var ids: [ID] {
        var a = address
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == 0, size > 0,
              size % 4 == 0 else { return [] }
        var result = [ID](repeating: 0, count: Int(size/4))
        let status = result.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(object, &a, 0, nil, &size, $0.baseAddress!)
        }
        return status == 0 ? Array(result.prefix(Int(size/4))) : []
    }

    func write<T: BitwiseCopyable>(_ value: T) -> Bool {
        var a = address
        var copy = value
        return writable && AudioObjectSetPropertyData(object, &a, 0, nil,
            UInt32(MemoryLayout<T>.size), &copy) == noErr
    }
}

let defaultInput = Property(system, kAudioHardwarePropertyDefaultInputDevice)
let defaultOutput = Property(system, kAudioHardwarePropertyDefaultOutputDevice)
let deviceList = Property(system, kAudioHardwarePropertyDevices)
let processList = Property(system, kAudioHardwarePropertyProcessObjectList)
let restarted = Property(system, kAudioHardwarePropertyServiceRestarted)
let volumeSelectors = [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar]

func validStereo(_ f: AudioStreamBasicDescription?, rate: Double) -> Bool {
    guard let f else { return false }
    let planar = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
    return f.mFormatID == kAudioFormatLinearPCM && f.mFormatFlags & kAudioFormatFlagIsFloat != 0 &&
           f.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 && f.mBitsPerChannel == 32 &&
           f.mChannelsPerFrame == 2 && f.mBytesPerFrame == (planar ? 4 : 8) &&
           f.mSampleRate == rate && rate > 0
}

public struct SoundDevice: Identifiable, Sendable {
    public let id: UInt32
    public let uid: String
    public let name: String
    public let symbol: String
    public let isBluetooth: Bool
    public let isInput: Bool
    var scope: UInt32 { isInput ? input : output }
    public let selected: Bool
    public let volume: Float?
    public let muted: Bool?
    let volumeProperty: Property?
    public var sampleRate: Double { rate }
    public var supportsReopenTest: Bool {
        let transport = Property(id, kAudioDevicePropertyTransportType).number
        return stream != nil && (transport == kAudioDeviceTransportTypeUSB || transport == kAudioDeviceTransportTypeBuiltIn)
    }
    let rate: Double
    let stream: ID?

    init?(_ id: ID, selected: ID?, isInput: Bool) {
        self.isInput = isInput
        let scope = isInput ? input : output
        let streams = Property(id, kAudioDevicePropertyStreams, scope).ids
        guard !streams.isEmpty, Property(id, kAudioDevicePropertyDeviceIsAlive).number != 0,
              Property(id, kAudioDevicePropertyIsHidden).number != 1,
              Property(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, scope).number != 0,
              let uid = Property(id, kAudioDevicePropertyDeviceUID).string,
              !uid.hasPrefix("org.mixbloom.tap.") else { return nil }
        self.id = id
        self.uid = uid
        self.name = (Property(id, kAudioObjectPropertyName).string ?? uid).trimmingCharacters(in: .whitespaces)
        self.selected = selected == id
        let transport = Property(id, kAudioDevicePropertyTransportType).number
        isBluetooth = transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: symbol = isInput ? "mic" : "laptopcomputer"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: symbol = isInput ? "headphones.circle" : "headphones"
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI: symbol = "display"
        case kAudioDeviceTransportTypeAirPlay: symbol = "airplayaudio"
        case kAudioDeviceTransportTypeUSB: symbol = isInput ? "mic.fill" : "hifispeaker"
        default: symbol = "waveform"
        }
        let control = volumeSelectors.map { Property(id, $0, scope) }.first {
            $0.writable && $0.read(Float(0))?.isFinite == true
        }
        volumeProperty = control
        volume = control?.read(Float(0))
        let mute = Property(id, kAudioDevicePropertyMute, scope)
        muted = mute.writable ? mute.number.map { $0 != 0 } : nil
        let hz = Property(id, kAudioDevicePropertyNominalSampleRate).read(0.0) ?? 0
        rate = hz
        let format = Property(streams[0], kAudioStreamPropertyVirtualFormat).read(AudioStreamBasicDescription())
        let hog = Property(id, kAudioDevicePropertyHogMode).read(pid_t(-1)) ?? -1
        stream = !isInput && streams.count == 1 && validStereo(format, rate: hz) && hog == -1 &&
            transport != kAudioDeviceTransportTypeAggregate ? streams[0] : nil
    }
}

public struct AudioApp: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let url: URL?
    public let route: Route?
}

public struct Inventory: Sendable {
    public let inputs: [SoundDevice]
    public let outputs: [SoundDevice]
    public let apps: [AudioApp]
    let watched: Set<Property>

    // Direct A2DP removes the native headset endpoint. Use the remaining
    // default stereo device as the tap clock, never change a hardware rate.
    public func clock(for destination: SoundDevice) -> SoundDevice? {
        if let selected = outputs.first(where: \.selected), selected.uid != destination.uid {
            return selected.stream == nil ? nil : selected
        }
        return outputs.first { $0.stream != nil &&
            Property($0.id, kAudioDevicePropertyTransportType).number == kAudioDeviceTransportTypeBuiltIn }
    }

    public init() {
        let selected = defaultOutput.number
        let selectedInput = defaultInput.number
        let ids = deviceList.ids
        let devices = ids.compactMap { SoundDevice($0, selected: selected, isInput: false) }
        inputs = ids.compactMap { SoundDevice($0, selected: selectedInput, isInput: true) }
        self.outputs = devices
        var watch: Set<Property> = [deviceList, defaultOutput, defaultInput, processList, restarted]
        for d in devices + inputs {
            for key in [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyHogMode,
                        kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyName] {
                watch.insert(Property(d.id, key))
            }
            for key in volumeSelectors + [kAudioDevicePropertyMute, kAudioDevicePropertyStreams] {
                watch.insert(Property(d.id, key, d.scope))
            }
            for stream in Property(d.id, kAudioDevicePropertyStreams, d.scope).ids {
                watch.insert(Property(stream, kAudioStreamPropertyVirtualFormat))
            }
        }
        var groups: [String: (String, URL?, [ID], Set<ID>)] = [:]
        for object in processList.ids {
            let running = Property(object, kAudioProcessPropertyIsRunningOutput)
            let destinations = Property(object, kAudioProcessPropertyDevices, output)
            watch.formUnion([running, destinations])
            guard running.number == 1,
                  let pid = Property(object, kAudioProcessPropertyPID).read(pid_t(0)),
                  pid > 0, pid != getpid() else { continue }
            let app = NSRunningApplication(processIdentifier: pid)
            let raw = Property(object, kAudioProcessPropertyBundleID).string
            var url = app?.bundleURL
            // A bundled renderer belongs to the outer .app. Never infer by a name prefix.
            if let path = app?.executableURL?.path, let end = path.range(of: ".app/Contents/") {
                url = URL(fileURLWithPath: String(path[..<end.lowerBound]) + ".app")
            }
            let bundle = url.flatMap { Bundle(url: $0) }
            guard let key = bundle?.bundleIdentifier ?? app?.bundleIdentifier ?? raw,
                  !key.isEmpty, key != Bundle.main.bundleIdentifier, key != "com.apple.audio.coreaudiod" else { continue }
            // System sound effects and unowned XPC clients are not user applications.
            guard !key.lowercased().hasSuffix("systemsoundserverd"),
                  app?.executableURL?.lastPathComponent != "systemsoundserverd",
                  url?.pathExtension != "xpc" else { continue }
            let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? url?.deletingPathExtension().lastPathComponent ?? app?.localizedName ?? key
            if groups[key] == nil { groups[key] = (name, url, [], []) }
            groups[key]?.2.append(object)
            let outputs = destinations.ids
            groups[key]?.3.formUnion(outputs.isEmpty ? [0] : outputs)
        }
        apps = groups.map { key, value in
            var route: Route?
            if value.3.count == 1, let d = devices.first(where: { $0.id == value.3.first }), let stream = d.stream {
                route = Route(device: d.id, uid: d.uid, stream: stream, rate: d.rate, processes: value.2)
            }
            return AudioApp(id: key, name: value.0, url: value.1, route: route)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        watched = watch
    }
}
