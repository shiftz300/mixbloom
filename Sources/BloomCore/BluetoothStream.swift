import Foundation
import Darwin
import GainRT

public struct StreamStatus: Sendable {
    public let appID: String
    public let deviceUID: String?
    public let deviceName: String
    public let codec: String
    public let bitrate: Int?
    public let sending: Bool
    public let output: SoundDevice?
    public let profile: CodecProfile
    public let closing: Bool
    public let volume: Float
    public let muted: Bool
}

// The coordinator owns route selection and tap lifetime. Only the sender queue
// touches the socket and consumes PCM. It never waits for HAL or the coordinator.
final class BluetoothStream {
    enum Event: Sendable {
        case changed
        case rejected
        case failed(String)
    }

    let appID: String
    private(set) var route: Route
    let target: String?
    let child: Process
    let output: SoundDevice?
    private(set) var closing = false
    private let queue = DispatchQueue(label: "org.mixbloom.bluetooth", qos: .userInitiated)
    private let sender: Sender
    private let timer: DispatchSourceTimer

    init(appID: String, route: Route, device: SoundDevice?, profile: CodecProfile, direct: Bool) throws {
        self.appID = appID
        self.route = route
        target = device?.uid
        output = direct ? device : nil
        sender = try Sender(route: route, device: device, profile: profile, direct: direct)
        child = sender.child
        timer = DispatchSource.makeTimerSource(queue: queue)
    }

    var ready: Bool { queue.sync { sender.ready } }
    var sending: Bool { queue.sync { sender.sending } }
    #if DEBUG
    var transferredBytes: UInt64 { queue.sync { sender.transferredBytes } }
    #endif

    var status: StreamStatus {
        queue.sync {
            StreamStatus(appID: appID, deviceUID: target, deviceName: sender.deviceName,
                         codec: sender.profile.codec.title, bitrate: sender.bitrate,
                         sending: sender.sending && !sender.changingCodec && !closing, output: output, profile: sender.profile,
                         closing: closing, volume: sender.volume, muted: sender.muted)
        }
    }

    func setLevel(volume: Float? = nil, muted: Bool? = nil) {
        queue.sync {
            if let volume { sender.volume = volume }
            if let muted { sender.muted = muted }
        }
    }

    @discardableResult func changeProfile(_ profile: CodecProfile) -> Bool {
        guard !closing else { return false }
        return queue.sync { sender.changeProfile(profile) }
    }

    func follow(_ source: Route) {
        guard !closing, source.uid == route.uid, source.rate != route.rate,
              let rate = Int(exactly: source.rate) else { return }
        route = source
        queue.sync {
            sender.inputs.removeAll()
            sender.sourceRate = rate
        }
    }

    func accepts(_ id: String, _ source: Route?) -> Bool {
        guard !closing, let source else { return false }
        if output == nil { return id == appID && source == route && ready }
        return source.uid == route.uid && source.rate == route.rate && sending
    }

    // A synchronous detach fences the last read before MBGainFree.
    func attach(_ reader: PCMReader, for id: String) {
        queue.sync { sender.inputs[id] = reader }
    }

    func detach(_ id: String) {
        queue.sync { sender.inputs[id] = nil }
    }

    func start(notify: @escaping @Sendable (Event) -> Void) {
        timer.schedule(deadline: .now(), repeating: .milliseconds(40))
        timer.setEventHandler { [weak timer, sender] in
            guard let timer, !timer.isCancelled else { return }
            do {
                let wasReady = sender.ready
                let wasSending = sender.sending
                let profile = sender.profile
                let bitrate = sender.bitrate
                try sender.poll()
                guard sender.ready else { return }
                if !wasReady {
                    timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
                }
                if sender.adjustmentRejected {
                    sender.adjustmentRejected = false
                    notify(.rejected)
                } else if !wasReady || wasSending != sender.sending ||
                            profile != sender.profile || bitrate != sender.bitrate {
                    notify(.changed)
                }
                try sender.pump()
            } catch {
                timer.cancel()
                notify(.failed(String(describing: error)))
            }
        }
        timer.resume()
    }

    func close() {
        closing = true
        timer.cancel()
        queue.sync {
            sender.inputs.removeAll()
            sender.close()
        }
    }
}

private final class Sender {
    var sourceRate: Int
    private var clockRate: Int
    private var switching: CodecProfile?
    private var awaitingClock = false
    private var switchDeadline = DispatchTime.distantFuture
    let direct: Bool
    let deviceName: String
    var inputs: [String: PCMReader] = [:]
    private(set) var profile: CodecProfile
    private var adjustment: CodecProfile?
    private var sentAdjustment = false
    var adjustmentRejected = false
    let child: Process
    var volume: Float
    var muted: Bool
    private var mix = [Float](repeating: 0, count: 4096 * 2)
    private var epoch: UInt64 = 0
    private var produced: UInt64 = 0
    private var connectionLimit: Int { direct ? 55 : 15 }
    private let socket: FileHandle
    private let started = DispatchTime.now()
    private var lastProgress = DispatchTime.now()
    private var pending = [UInt8](repeating: 0, count: 4096 * 6 + 8)
    #if DEBUG
    private(set) var transferredBytes: UInt64 = 0
    #endif
    private var sent = 0
    private var length = 0
    private(set) var ready = false
    private(set) var sending = false
    private(set) var bitrate: Int?
    private var reply = [UInt8](repeating: 0, count: 3)
    private var received = 0

    init(route: Route, device: SoundDevice?, profile: CodecProfile, direct: Bool) throws {
        guard route.rate == Double(profile.rate) else { throw AudioError("采样率不匹配") }
        #if !DEBUG
        guard device != nil else { throw AudioError("未选择耳机") }
        #endif
        self.direct = direct
        let level = device?.volume ?? 0.5
        volume = direct && level > 0 ? min(1, level + 2.0 / 16) : level
        muted = device?.muted ?? false
        sourceRate = profile.rate
        clockRate = profile.rate
        self.deviceName = device?.name ?? "--offline"
        self.profile = profile
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw AudioError("无法建立音频通道") }
        socket = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        let peer = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        defer { try? peer.close() }
        var yes: Int32 = 1
        guard fcntl(pair[0], F_SETFD, FD_CLOEXEC) == 0,
              fcntl(pair[0], F_SETFL, O_NONBLOCK) == 0,
              setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0
        else { throw AudioError("无法配置音频通道") }
        // Allow short radio pauses to drain through the paced encoder.
        // This is capacity, not prefill. The helper also checks PCM age.
        var receiveLimit = Int32(192000 * 6 / 5)
        _ = setsockopt(pair[1], SOL_SOCKET, SO_RCVBUF, &receiveLimit, socklen_t(MemoryLayout.size(ofValue: receiveLimit)))
        Self.sizeSendBuffer(pair[0], rate: profile.rate)
        child = CodecProbe.task(for: device, profile: profile)
        child.arguments?.append(direct ? "--direct" : "--stream")
        #if DEBUG
        if ProcessInfo.processInfo.environment["MIXBLOOM_TRACE"] == "1" {
            child.standardError = FileHandle.standardError
            child.standardOutput = FileHandle.standardOutput
        }
        #endif
        child.standardInput = peer
        try child.run()
    }

    private static func sizeSendBuffer(_ fd: Int32, rate: Int) {
        var bytes = Int32(rate * 6 / 5)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bytes, socklen_t(MemoryLayout.size(ofValue: bytes)))
    }

    var changingCodec: Bool {
        (switching ?? adjustment ?? profile).codec != profile.codec
    }

    // The direct helper reports the other available endpoint's AVDTP
    // sample-rate mask before START. Offline encoders have no physical peer.
    private var alternateRates: Int?

    func changeProfile(_ next: CodecProfile) -> Bool {
        guard direct, adjustment == nil, switching == nil, next.rate == sourceRate, sending else { return false }
        if next.codec != profile.codec, let alternateRates {
            let rates = [192000, 176400, 96000, 88200, 48000, 44100]
            guard let index = rates.firstIndex(of: next.rate),
                  alternateRates & (1 << index) != 0 else { return false }
        }
        adjustment = next
        sentAdjustment = false
        return true
    }

    // R: negotiated and initialized. S: first media write completed.
    func poll() throws {
        let result = reply.withUnsafeMutableBytes { bytes in
            recv(socket.fileDescriptor, bytes.baseAddress!.advanced(by: received), bytes.count - received, 0)
        }
        if !child.isRunning {
            throw AudioError(CodecProbe.failure(child.terminationStatus))
        }
        // The peer may close its socket just before Process publishes the exit
        // status. During negotiation the original output is still active.
        if result == 0 && (ready || DispatchTime.now() > started + .seconds(connectionLimit)) {
            throw AudioError("蓝牙连接已断开")
        }
        if result < 0 && errno != EAGAIN && errno != EINTR { throw AudioError("传输通道断开") }
        if result > 0 { received += result }
        if received == reply.count {
            received = 0
            let code = reply[0]
            let value = (Int(reply[1]) << 8) | Int(reply[2])
            switch code {
            case 67 where direct && (!ready || changingCodec): alternateRates = value // C
            case 82 where !ready:
                ready = true
                lastProgress = .now()
            case 82 where awaitingClock:
                guard let next = switching,
                      next.codec == profile.codec ? value * 100 == next.rate : value == 0
                else { throw AudioError("编码切换响应无效") }
                clockRate = next.rate
                Self.sizeSendBuffer(socket.fileDescriptor, rate: clockRate)
                epoch = 0
                produced = 0
                awaitingClock = false
                lastProgress = .now()
            case 83 where ready && (!sending || switching != nil) && !awaitingClock && value > 0:
                if let next = switching {
                    profile = next
                    switching = nil
                    switchDeadline = .distantFuture
                }
                bitrate = value
                sending = true
            case 66 where sending && value > 0: bitrate = value // B: adaptive tier
            case 84: throw AudioError(CodecProbe.failure(17)) // T: missing media completion
            case 81, 70: // Q = first packet at new quality, F = prior quality retained
                guard let next = adjustment else { throw AudioError("码率响应无效") }
                if code == 81 {
                    guard sending, value > 0 else { throw AudioError("码率响应无效") }
                    profile = next
                    bitrate = value
                } else { adjustmentRejected = true }
                adjustment = nil
            default: throw AudioError("编码器响应无效")
            }
        }
        if !ready && DispatchTime.now() > started + .seconds(connectionLimit) { throw AudioError("耳机连接超时") }
        if DispatchTime.now() > switchDeadline { throw AudioError("耳机编码切换超时") }
        // Give the helper time to resolve outstanding media writes first.
        if ready && !awaitingClock && DispatchTime.now() > lastProgress + .seconds(sending ? 7 : 1) {
            throw AudioError("蓝牙发送无响应")
        }
        if !sending && DispatchTime.now() > started + .seconds(connectionLimit + 3) { throw AudioError("未收到传输确认") }
    }

    func pump() throws {
        // Backpressure must never fill a tap FIFO and restore speaker output.
        // Finish the outstanding socket record, skip stale PCM and rebase the
        // producer clock instead of bursting seconds of old audio on recovery.
        if sent != length {
            if DispatchTime.now() > lastProgress + .milliseconds(45) {
                for input in inputs.values { input.discard() }
                epoch = 0
                produced = 0
            }
            try flush()
            return
        }
        if !direct, let source = inputs.values.first {
            length = source.readPCM(&pending)
            sent = 0
            try flush()
        } else {
            try pumpOutput()
        }
    }

    // Keep the headset clock running with silence while HAL starts a tap.
    private func pumpOutput() throws {
        if sourceRate != clockRate || awaitingClock {
            // Drain new-format samples during negotiation. Never play them
            // at the previous clock or let the callback FIFO overflow.
            for input in inputs.values { input.discard() }
        }
        if awaitingClock { return }
        let codecChange = adjustment.map { $0.codec != profile.codec } ?? false
        if direct, sending, switching == nil, codecChange || (sourceRate != clockRate && adjustment == nil) {
            var next = adjustment ?? profile
            adjustment = nil
            next.rate = sourceRate
            guard next.rate == sourceRate else { throw AudioError("编码不支持当前采样率") }
            pending.withUnsafeMutableBytes { bytes in
                // Bit 15 marks a command, bit 14 selects the other codec.
                let flags = codecChange ? 0xc000 : 0x8000
                bytes.storeBytes(of: UInt16(flags | (sourceRate / 100)), as: UInt16.self)
                bytes.storeBytes(of: UInt16(next.bitrate), toByteOffset: 2, as: UInt16.self)
            }
            sent = 0
            length = 4
            awaitingClock = true
            switching = next
            switchDeadline = .now() + .seconds(codecChange ? 14 : 7)
        } else {
            let now = DispatchTime.now().uptimeNanoseconds
            if epoch == 0 { epoch = now }
            let due = UInt64(Double(now - epoch) * Double(clockRate) / 1e9)
            guard due > produced else { return }
            if due - produced >= UInt64(clockRate) / 10 {
                for input in inputs.values { input.discard() }
                produced = due
                return
            }
            let n = UInt32(min(4096, due - produced))
            mix.withUnsafeMutableBufferPointer { $0.baseAddress?.update(repeating: 0, count: Int(n)*2) }
            if sourceRate == clockRate {
                for source in inputs.values { source.mix(into: &mix, frames: n) }
            }
            let change = sentAdjustment ? nil : adjustment
            let quality = change.map { UInt16($0.bitrate) } ?? UInt16.max
            if change != nil { sentAdjustment = true }
            // The local menu stream carries a monotonic enqueue time. A short
            // queue can still contain old PCM after a blocked Bluetooth write.
            let header = direct ? 8 : 0
            pending.withUnsafeMutableBytes { bytes in
                if direct {
                    bytes.storeBytes(of: UInt16(n), as: UInt16.self)
                    bytes.storeBytes(of: quality, toByteOffset: 2, as: UInt16.self)
                    let stamp = UInt32(truncatingIfNeeded: clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000)
                    bytes.storeBytes(of: stamp, toByteOffset: 4, as: UInt32.self)
                }
                MBPackPCM24(mix, bytes.baseAddress!.advanced(by: header).assumingMemoryBound(to: UInt8.self),
                            n, muted ? 0 : volume)
            }
            produced += UInt64(n)
            length = Int(n) * 6 + header
            sent = 0
        }
        try flush()
    }

    private func flush() throws {
        guard sent < length else { return }
        let count = pending.withUnsafeBytes { bytes in
            send(socket.fileDescriptor, bytes.baseAddress!.advanced(by: sent), length - sent, 0)
        }
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else { throw AudioError("编码器断开") }
        #if DEBUG
        transferredBytes += UInt64(count)
        #endif
        sent += count
        lastProgress = .now()
    }

    func close() {
        try? socket.close()
        // EOF lets the peer close the AVDTP session. Bound a stuck public API call.
        DispatchQueue.global().asyncAfter(deadline: .now() + (direct ? 35 : 3)) { [child] in
            if child.isRunning { child.terminate() }
        }
    }
}
