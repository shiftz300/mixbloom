import CoreAudio
import Foundation
import GainRT

struct AudioError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
    static func check(_ status: OSStatus, _ stage: String) throws {
        if status != noErr { throw AudioError("\(stage) (\(status))") }
    }
}

// Owned exclusively by AudioCoordinator.queue, including teardown on failed starts.
final class TapSession {
    let route: Route
    private var tap: ID = 0
    private var aggregate: ID = 0
    private var state: OpaquePointer?
    private var lastProgress = DispatchTime.now()
    private var callbacks: UInt32 = 0
    private var gain: Float
    private let uid = "org.mixbloom.tap." + UUID().uuidString

    private var deadline = DispatchTime.distantFuture
    var connected: Bool { state != nil }

    init(_ plan: Plan) throws {
        route = plan.route
        gain = plan.gain
        do {
            try prepare()
            deadline = .now() + .milliseconds(400)
        } catch {
            close()
            throw error
        }
    }

    private func prepare() throws {
        let desc = CATapDescription(processes: route.processes, deviceUID: route.uid, stream: 0)
        desc.name = "MixBloom"
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        if #available(macOS 26, *) { desc.isProcessRestoreEnabled = false }
        try AudioError.check(AudioHardwareCreateProcessTap(desc, &tap), "无法捕获应用音频，请检查系统音频录制权限")
        let format = Property(tap, kAudioTapPropertyFormat).read(AudioStreamBasicDescription())
        guard validStereo(format, rate: route.rate) else { throw AudioError("应用与输出格式不匹配") }
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MixBloom",
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: route.uid,
            kAudioAggregateDeviceSubDeviceListKey: [[
                kAudioSubDeviceUIDKey: route.uid, kAudioSubDeviceDriftCompensationKey: false
            ]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: false
            ]]
        ]
        try AudioError.check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate), "无法建立临时音频设备")
    }

    // HAL publishes the aggregate streams asynchronously. Never wait on the
    // control queue: it also handles Bypass and teardown.
    func connectIfReady() throws -> Bool {
        if connected { return true }
        guard aggregate != 0, tap != 0 else { throw AudioError("调音会话已结束") }
        let physicalInputs = Property(route.device, kAudioDevicePropertyStreams, input).ids.count
        let sources = Property(aggregate, kAudioDevicePropertyStreams, input).ids
        let sinks = Property(aggregate, kAudioDevicePropertyStreams, output).ids
        guard sources.count == physicalInputs + 1, sinks.count == 1,
              let source = sources.last, let sink = sinks.first,
              [source, sink].allSatisfy({ validStereo(Property($0, kAudioStreamPropertyVirtualFormat)
                    .read(AudioStreamBasicDescription()), rate: route.rate) }) else {
            if DispatchTime.now() >= deadline { throw AudioError("输出格式未就绪") }
            return false
        }
        guard Property(route.device, kAudioDevicePropertyStreams, output).ids == [route.stream],
              Property(route.device, kAudioDevicePropertyDeviceUID).string == route.uid,
              Property(route.device, kAudioDevicePropertyNominalSampleRate).read(0.0) == route.rate,
              (Property(route.device, kAudioDevicePropertyHogMode).read(pid_t(-1)) ?? -1) == -1,
              route.processes.allSatisfy({
                  Property($0, kAudioProcessPropertyIsRunningOutput).number == 1 &&
                  Property($0, kAudioProcessPropertyDevices, output).ids == [route.device]
              }), let state = MBGainCreate(gain, route.rate) else {
            throw AudioError("输出已变化或无法以原格式播放")
        }
        self.state = state
        try AudioError.check(MBGainConnect(state, aggregate, UInt32(physicalInputs + 1)), "无法启动音频输出")
        lastProgress = .now()
        return true
    }

    private(set) var redirected = false
    func redirect(_ enabled: Bool) -> Bool {
        guard let state else { return false }
        guard MBGainRedirect(state, enabled) else { return false }
        redirected = enabled
        return true
    }

    var reader: PCMReader? {
        guard redirected, let state else { return nil }
        return PCMReader(state: state)
    }

    func update(_ gain: Float) {
        self.gain = gain
        if let state { MBGainSet(state, gain) }
    }
    #if DEBUG
    func marker(_ muted: Bool) -> Bool { state.map { MBGainMarker($0, muted) } ?? false }
    #endif
    var isRunning: Bool { state.map { MBGainCallbacks($0) > 0 } ?? false }
    var faulted: Bool {
        guard let state else { return false }
        let count = MBGainCallbacks(state)
        if callbacks != count {
            callbacks = count
            lastProgress = .now()
        }
        return MBGainFaulted(state) || DispatchTime.now() > lastProgress + .seconds(2)
    }

    func close() {
        let status = state.map { MBGainDisconnect($0) } ?? noErr
        let destroyed = aggregate == 0 || AudioHardwareDestroyAggregateDevice(aggregate) == noErr
        aggregate = 0
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
        // If HAL refused both removals, the callback may still own this memory.
        if let state, status == noErr || destroyed { MBGainFree(state) }
        state = nil
    }

    deinit { close() }
}

// Borrowed only between BluetoothStream.attach and detach (or close).
struct PCMReader {
    fileprivate let state: OpaquePointer

    func discard() { MBGainDiscard(state) }

    func mix(into buffer: inout [Float], frames: UInt32) {
        _ = MBGainMix(state, &buffer, frames)
    }

    func readPCM(_ bytes: inout [UInt8]) -> Int {
        let capacity = UInt32(bytes.count / 6)
        return Int(MBGainReadPCM24(state, &bytes, capacity)) * 6
    }
}
