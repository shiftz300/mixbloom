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

// All I/O here runs on the control queue. The encoder has no capture permissions
// or system-wide audio input. A socket pair keeps PCM out of files and logs.
final class BluetoothStream {
    let appID: String
    let route: Route
    let target: String?
    let deviceName: String
    private(set) var profile: CodecProfile
    private var adjustment: CodecProfile?
    private var sentAdjustment = false
    var adjustmentRejected = false
    let child: Process
    let output: SoundDevice?
    var volume: Float
    var muted: Bool
    private(set) var closing = false
    private var mix = [Float](repeating: 0, count: 4096 * 2)
    private var epoch: UInt64 = 0
    private var produced: UInt64 = 0
    private var connectionLimit: Int { output == nil ? 15 : 55 }
    private let socket: FileHandle
    private let started = DispatchTime.now()
    private var lastProgress = DispatchTime.now()
    private var pending = [UInt8](repeating: 0, count: 4096 * 6 + 4)
    #if DEBUG
    private(set) var transferredBytes: UInt64 = 0
    #endif
    private var sent = 0
    private var length = 0
    private(set) var ready = false
    var redirected = false
    private(set) var sending = false
    private(set) var bitrate: Int?
    private var reply = [UInt8](repeating: 0, count: 3)
    private var received = 0

    var status: StreamStatus {
        StreamStatus(appID: appID, deviceUID: target, deviceName: deviceName, codec: profile.codec.title, bitrate: bitrate,
                     sending: sending && !closing, output: output, profile: profile, closing: closing,
                     volume: volume, muted: muted)
    }

    init(appID: String, route: Route, device: SoundDevice?, profile: CodecProfile, direct: Bool = false) throws {
        guard route.rate == Double(profile.rate) else { throw AudioError("采样率不匹配") }
        #if !DEBUG
        guard device != nil else { throw AudioError("未选择耳机") }
        #endif
        output = direct ? device : nil
        volume = device?.volume ?? 0.5
        muted = device?.muted ?? false
        self.appID = appID
        self.route = route
        self.target = device?.uid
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
        // A tiny local socket hides congestion from LDAC ABR (which observes
        // queued 10 ms blocks). Direct mode also has to absorb transient
        // radio stalls during profile setup. Capacity is not prefilled.
        var buffer = Int32(profile.rate * 6 * (direct ? 4 : 1) / 10)
        _ = setsockopt(pair[0], SOL_SOCKET, SO_SNDBUF, &buffer, socklen_t(MemoryLayout.size(ofValue: buffer)))
        _ = setsockopt(pair[1], SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout.size(ofValue: buffer)))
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

    func changeBitrate(_ next: CodecProfile) {
        guard adjustment == nil, sending, !closing else { return }
        adjustment = next
        sentAdjustment = false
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
            let kbps = (Int(reply[1]) << 8) | Int(reply[2])
            switch code {
            case 82 where !ready:
                ready = true
                lastProgress = .now()
            case 83 where ready && !sending && kbps > 0:
                bitrate = kbps
                sending = true
            case 66 where sending && kbps > 0: bitrate = kbps // B: adaptive tier
            case 84: throw AudioError(CodecProbe.failure(17)) // T: missing media completion
            case 81, 70: // Q = first packet at new quality, F = prior quality retained
                guard let next = adjustment else { throw AudioError("码率响应无效") }
                if code == 81 {
                    guard sending, kbps > 0 else { throw AudioError("码率响应无效") }
                    profile = next
                    bitrate = kbps
                } else { adjustmentRejected = true }
                adjustment = nil
            default: throw AudioError("编码器响应无效")
            }
        }
        if !ready && DispatchTime.now() > started + .seconds(connectionLimit) { throw AudioError("耳机连接超时") }
        if ready && DispatchTime.now() > lastProgress + .seconds(1) { throw AudioError("音频传输中断") }
        if !sending && DispatchTime.now() > started + .seconds(connectionLimit + 3) { throw AudioError("未收到传输确认") }
    }

    // The menu route follows one output clock. Never mix other devices or
    // Bypass sessions. Keep the link primed with silence between songs.
    func includes(_ route: Route?) -> Bool {
        guard output != nil, let route else { return false }
        return route.uid == self.route.uid && route.rate == self.route.rate
    }

    func pumpOutput(_ sessions: [String: TapSession]) throws {
        if sent == length {
            let now = DispatchTime.now().uptimeNanoseconds
            if epoch == 0 { epoch = now }
            let due = UInt64(Double(now - epoch) * route.rate / 1e9)
            guard due > produced else { return }
            // A late pump is not a broken link. poll() checks for lack of
            // forward progress, and each tap has its own overrun protection.
            guard due - produced < UInt64(route.rate) else { throw AudioError("蓝牙写入超时") }
            let n = UInt32(min(4096, due - produced))
            mix.withUnsafeMutableBufferPointer { $0.baseAddress?.update(repeating: 0, count: Int(n)*2) }
            if sending {
                for session in sessions.values where includes(session.route) && session.connected {
                    if !session.redirected && !session.redirect(true) { throw AudioError("无法连接应用音频") }
                    try session.mix(into: &mix, frames: n)
                }
            }
            let change = sentAdjustment ? nil : adjustment
            let quality = change.map { UInt16($0.bitrate) } ?? UInt16.max
            if change != nil { sentAdjustment = true }
            pending.withUnsafeMutableBytes { bytes in
                bytes.storeBytes(of: UInt16(n), as: UInt16.self)
                bytes.storeBytes(of: quality, toByteOffset: 2, as: UInt16.self)
                MBPackPCM24(mix, bytes.baseAddress!.advanced(by: 4).assumingMemoryBound(to: UInt8.self),
                            n, muted ? 0 : volume)
            }
            produced += UInt64(n)
            length = Int(n) * 6 + 4
            sent = 0
        }
        try flush()
    }

    func pump(_ session: TapSession) throws {
        if sent == length {
            length = try session.readPCM(&pending)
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
        closing = true
        try? socket.close()
        // EOF lets the peer close the AVDTP session. Bound a stuck public API call.
        DispatchQueue.global().asyncAfter(deadline: .now() + (output == nil ? 3 : 35)) { [child] in
            if child.isRunning { child.terminate() }
        }
    }
}
