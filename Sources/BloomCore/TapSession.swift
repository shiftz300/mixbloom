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
    private let uid = "org.mixbloom.tap." + UUID().uuidString

    init(_ plan: Plan) throws {
        route = plan.route
        do {
            try start(plan.gain)
        } catch {
            close()
            throw error
        }
    }

    private func start(_ gain: Float) throws {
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
        // The aggregate's streams are published asynchronously by HAL.
        let physicalInputs = Property(route.device, kAudioDevicePropertyStreams, input).ids.count
        var ready = false
        for _ in 0..<40 {
            let sources = Property(aggregate, kAudioDevicePropertyStreams, input).ids
            let sinks = Property(aggregate, kAudioDevicePropertyStreams, output).ids
            if sources.count == physicalInputs + 1, sinks.count == 1,
               let source = sources.last, let sink = sinks.first,
               [source, sink].allSatisfy({ validStereo(Property($0, kAudioStreamPropertyVirtualFormat)
                   .read(AudioStreamBasicDescription()), rate: route.rate) }) {
                ready = true
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard ready, Property(route.device, kAudioDevicePropertyStreams, output).ids == [route.stream],
              Property(route.device, kAudioDevicePropertyDeviceUID).string == route.uid,
              route.processes.allSatisfy({ Property($0, kAudioProcessPropertyDevices, output).ids == [route.device] }),
              let state = MBGainCreate(gain, route.rate) else {
            throw AudioError("输出已变化或无法以原格式播放")
        }
        self.state = state
        try AudioError.check(MBGainConnect(state, aggregate, UInt32(physicalInputs + 1)), "无法启动音频输出")
        lastProgress = .now()
    }

    func redirect(_ enabled: Bool) -> Bool {
        guard let state else { return false }
        return MBGainRedirect(state, enabled)
    }

    func readPCM(_ bytes: inout [UInt8]) throws -> Int {
        guard let state, !MBGainOverflowed(state) else { throw AudioError("蓝牙传输积压") }
        let capacity = UInt32(bytes.count / 6)
        return Int(MBGainReadPCM24(state, &bytes, capacity)) * 6
    }

    func update(_ gain: Float) { if let state { MBGainSet(state, gain) } }
    #if DEBUG
    func marker(_ muted: Bool) -> Bool { state.map { MBGainMarker($0, muted) } ?? false }
    #endif
    var isRunning: Bool { state.map { MBGainCallbacks($0) > 0 } ?? false }
    var faulted: Bool {
        guard let state else { return true }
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
