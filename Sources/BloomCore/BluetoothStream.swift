import Foundation
import Darwin

public struct StreamStatus: Sendable {
    public let appID: String
    public let deviceName: String
    public let codec: String
    public let sending: Bool
}

// All I/O here runs on the control queue. The encoder has no capture permissions
// or system-wide audio input. A socket pair keeps PCM out of files and logs.
final class BluetoothStream {
    let appID: String
    let route: Route
    let target: String?
    let deviceName: String
    let profile: CodecProfile
    let child = Process()
    private let socket: FileHandle
    private let started = DispatchTime.now()
    private var lastProgress = DispatchTime.now()
    private var pending = [UInt8](repeating: 0, count: 4096 * 6)
    private var sent = 0
    private var length = 0
    private(set) var ready = false
    private(set) var sending = false

    var status: StreamStatus {
        StreamStatus(appID: appID, deviceName: deviceName, codec: profile.codec.title, sending: sending)
    }

    init(appID: String, route: Route, device: SoundDevice?, profile: CodecProfile) throws {
        guard route.rate == Double(profile.rate) else { throw AudioError("采样率不匹配") }
        #if !DEBUG
        guard device != nil else { throw AudioError("未选择耳机") }
        #endif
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
        child.executableURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/CodecProbe.app/Contents/MacOS/CodecProbe")
        child.arguments = [deviceName] + profile.arguments + ["--stream"]
        child.standardInput = peer
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
    }

    // R: negotiated and initialized. S: first packet submitted successfully.
    func poll() throws {
        var code: UInt8 = 0
        let result = recv(socket.fileDescriptor, &code, 1, 0)
        if result == 0 || !child.isRunning { throw AudioError("耳机忙、已断开或编码不兼容") }
        if result < 0 && errno != EAGAIN && errno != EINTR { throw AudioError("传输通道断开") }
        if result == 1 {
            switch code {
            case 82 where !ready:
                ready = true
                lastProgress = .now()
            case 83 where ready: sending = true
            default: throw AudioError("编码器响应无效")
            }
        }
        if !ready && DispatchTime.now() > started + .seconds(15) { throw AudioError("耳机连接超时") }
        if ready && DispatchTime.now() > lastProgress + .seconds(1) { throw AudioError("音频传输中断") }
        if !sending && DispatchTime.now() > started + .seconds(18) { throw AudioError("未收到传输确认") }
    }

    func pump(_ session: TapSession) throws {
        if sent == length {
            length = try session.readPCM(&pending)
            sent = 0
        }
        guard sent < length else { return }
        let count = pending.withUnsafeBytes { bytes in
            send(socket.fileDescriptor, bytes.baseAddress!.advanced(by: sent), length - sent, 0)
        }
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else { throw AudioError("编码器断开") }
        sent += count
        lastProgress = .now()
    }

    func close() {
        try? socket.close()
        // EOF lets the peer close the AVDTP session. Bound a stuck public API call.
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [child] in
            if child.isRunning { child.terminate() }
        }
    }
}
