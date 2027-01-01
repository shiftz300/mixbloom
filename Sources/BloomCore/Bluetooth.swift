import Foundation

public struct CodecProfile: Codable, Equatable, Sendable {
    public enum Codec: String, Codable, CaseIterable, Sendable {
        case v5, ldac
        public var title: String { self == .v5 ? "LHDC V5" : "LDAC" }
        public var rates: [Int] {
            self == .v5 ? [44100, 48000, 96000, 192000] : [44100, 48000, 88200, 96000]
        }
    }

    public var codec: Codec = .v5
    private var v5Rate = 48000
    private var v5Quality = 0
    private var ldacRate = 48000
    private var ldacTier = 0

    public init() {}
    public var rate: Int {
        get { codec == .v5 ? v5Rate : ldacRate }
        set {
            guard codec.rates.contains(newValue) else { return }
            if codec == .v5 {
                v5Rate = newValue
                if !bitrates.contains(v5Quality) { v5Quality = 900 }
            } else { ldacRate = newValue }
        }
    }

    public var bitrates: [Int] {
        if codec == .ldac {
            return rate.isMultiple(of: 44100) ? [0, 303, 606, 909] : [0, 330, 660, 990]
        }
        // A 44.1 kHz frame at 1000 kbps exceeds the conservative 679-byte MTU.
        return [0, 320, 400, 480, 500, 525, 550, 600, 700, 750, 800, 825, 850, 900] + (rate == 44100 ? [] : [1000])
    }

    public var bitrate: Int {
        get { codec == .v5 ? v5Quality : bitrates[ldacTier] }
        set {
            guard let index = bitrates.firstIndex(of: newValue) else { return }
            if codec == .v5 { v5Quality = newValue } else { ldacTier = index }
        }
    }

    public var arguments: [String] { [codec.rawValue, String(rate), String(bitrate)] }

    public func save(_ defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: "codecProfile.v1")
    }

    public static func load(_ defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: "codecProfile.v1"),
              let p = try? JSONDecoder().decode(Self.self, from: data), p.valid else { return Self() }
        return p
    }

    fileprivate var valid: Bool {
        guard Codec.ldac.rates.contains(ldacRate), (0...3).contains(ldacTier),
              Codec.v5.rates.contains(v5Rate) else { return false }
        var v5 = self
        v5.codec = .v5
        return v5.bitrates.contains(v5Quality)
    }
}

// Keep the pre-existing profile as the default for newly connected headsets.
public struct CodecProfiles {
    private var fallback: CodecProfile
    private var devices: [String: CodecProfile]
    private let defaults: UserDefaults

    public init(_ defaults: UserDefaults = .standard) {
        self.defaults = defaults
        fallback = CodecProfile.load(defaults)
        let data = defaults.data(forKey: "deviceCodecs.v1")
        devices = data.flatMap { try? JSONDecoder().decode([String: CodecProfile].self, from: $0) }?
            .filter { $0.value.valid } ?? [:]
    }

    public subscript(uid: String) -> CodecProfile {
        get { devices[uid] ?? fallback }
        set {
            if uid.isEmpty {
                fallback = newValue
                fallback.save(defaults)
            } else {
                devices[uid] = newValue
                defaults.set(try? JSONEncoder().encode(devices), forKey: "deviceCodecs.v1")
            }
        }
    }
}

// Only one new headset at a time. Initial discovery may resume known modes,
// but is never a reason to change the default system output.
public struct BluetoothSwitch {
    private var previous: Set<String>?
    public init() {}
    public var initial: Bool { previous == nil }
    public mutating func connected(_ ids: Set<String>, enabled: Bool, resumeKnown: Bool = false) -> String? {
        defer { previous = ids }
        guard enabled, !initial || resumeKnown else { return nil }
        let added = ids.subtracting(previous ?? [])
        return added.count == 1 ? added.first : nil
    }
}

// Settings tests and live streams must resolve the same physical headset.
// Pass the UID privately to the helper, never print it or use it as a CLI flag.
public enum CodecProbe {
    public static func task(for device: SoundDevice?, profile: CodecProfile) -> Process {
        let task = Process()
        task.executableURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/CodecProbe.app/Contents/MacOS/CodecProbe")
        task.arguments = [device?.name ?? "--offline"] + profile.arguments
        if let device { task.environment = ["MIXBLOOM_OUTPUT_UID": device.uid] }
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        return task
    }

    public static func failure(_ status: Int32) -> String {
        switch status {
        case 1: "编码器初始化失败"
        case 2: "编码参数无效"
        case 3: "耳机未连接"
        case 4: "蓝牙连接失败"
        case 5: "耳机音频通道已占用"
        case 6: "耳机不支持当前编码或采样率"
        case 7: "耳机拒绝了编码配置"
        case 8: "无法区分同名耳机"
        case 9: "蓝牙数据包过大，请降低码率"
        case 10: "无法打开耳机信令通道"
        case 11: "无法打开耳机媒体通道"
        case 12: "耳机响应超时"
        case 13: "耳机拒绝打开音频流"
        case 14: "耳机拒绝启动音频流"
        case 15: "耳机未恢复立体声，请重新连接"
        case 16: "耳机麦克风正在使用，请结束通话后再切换"
        case 17: "蓝牙写入确认超时"
        default: "蓝牙发送已中断"
        }
    }
}
