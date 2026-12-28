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
    private var v5Quality = 400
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
        return [320, 400, 500, 525, 550, 600, 700, 750, 800, 825, 850, 900] + (rate == 44100 ? [] : [1000])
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
              var p = try? JSONDecoder().decode(Self.self, from: data),
              Codec.ldac.rates.contains(p.ldacRate), (0...3).contains(p.ldacTier),
              Codec.v5.rates.contains(p.v5Rate) else { return Self() }
        let saved = p.codec
        p.codec = .v5
        guard p.bitrates.contains(p.v5Quality) else { return Self() }
        p.codec = saved
        return p
    }
}

// Do not redirect output at launch, wake or on a volume notification.
public struct BluetoothSwitch {
    private var previous: Set<String>?
    public init() {}
    public mutating func connected(_ ids: Set<String>, enabled: Bool) -> String? {
        defer { previous = ids }
        guard enabled, let previous else { return nil }
        let added = ids.subtracting(previous)
        return added.count == 1 ? added.first : nil
    }
}
