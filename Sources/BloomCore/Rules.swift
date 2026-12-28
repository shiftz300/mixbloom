import Foundation

public struct Rule: Codable, Equatable, Sendable {
    public var volume: Float = 1
    public var muted = false
    public var bypass = false
    public init() {}

    public var gain: Float? {
        guard !bypass else { return nil }
        if muted { return 0 }
        return volume < 1 ? max(0, volume) : nil
    }
}

public typealias Rules = [String: Rule]

public enum Preferences {
    public static func load(_ defaults: UserDefaults = .standard) -> Rules {
        guard let bytes = defaults.data(forKey: "appRules.v1"),
              let rules = try? JSONDecoder().decode(Rules.self, from: bytes) else { return [:] }
        return rules.filter { !$0.key.isEmpty && (0...1).contains($0.value.volume) }
    }

    public static func save(_ rules: Rules, to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(rules.filter { $0.value != Rule() }), forKey: "appRules.v1")
    }
}

public struct Route: Hashable, Sendable {
    public let device: UInt32
    public let uid: String
    public let stream: UInt32
    public let rate: Double
    public let processes: [UInt32]
    public init(device: UInt32, uid: String, stream: UInt32, rate: Double, processes: [UInt32]) {
        self.device = device
        self.uid = uid
        self.stream = stream
        self.rate = rate
        self.processes = processes.sorted()
    }
}

public struct Plan: Equatable, Sendable {
    public var route: Route
    public var gain: Float

    public init?(_ rule: Rule, _ route: Route?, redirect: Bool = false) {
        guard !rule.bypass, let route, !route.processes.isEmpty,
              let gain = rule.gain ?? (redirect ? 1 : nil) else { return nil }
        self.route = route
        self.gain = gain
    }
}

public enum SpeakerSymbol {
    public static func name(volume: Float?, muted: Bool?) -> String {
        if muted == true || volume == 0 { return "speaker.slash.fill" }
        guard let volume else { return "speaker.wave.3.fill" }
        if volume <= 1.0 / 3 { return "speaker.wave.1.fill" }
        if volume <= 2.0 / 3 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }
}
