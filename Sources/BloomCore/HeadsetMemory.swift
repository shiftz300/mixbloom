import Foundation

// Presets can be edited before a headset has ever accepted a stream.
// Only an acknowledged direct stream or an explicit return to macOS
// changes the mode to resume. Native and software gain use different scales.
public struct HeadsetMemory {
    public struct Level: Codable, Equatable, Sendable {
        public let volume: Float
        public let muted: Bool

        public init(volume: Float, muted: Bool) {
            self.volume = volume
            self.muted = muted
        }

        static func initial(native: Float?, muted: Bool) -> Level {
            let value = native ?? 0.5
            return Level(volume: value > 0 ? min(1, value + 1.0 / 16) : 0, muted: muted)
        }
    }

    private struct State: Codable, Equatable {
        var codec: CodecProfile.Codec?
        var direct: Level?
        var system: Level?
    }

    private let defaults: UserDefaults?
    private var devices: [String: State]
    private static let key = "headsetPlayback.v1"

    public init(_ defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        devices = defaults?.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([String: State].self, from: $0) }?
            .filter { uid, state in
                !uid.isEmpty && [state.direct, state.system].compactMap { $0 }.allSatisfy {
                    (0...1).contains($0.volume)
                }
            } ?? [:]
    }

    public func resumeProfile(for uid: String, preset: CodecProfile) -> CodecProfile? {
        guard let codec = devices[uid]?.codec else { return nil }
        var profile = preset
        profile.codec = codec
        return profile
    }

    public func directLevel(for uid: String, native: Float?, muted: Bool) -> Level {
        devices[uid]?.direct ?? .initial(native: native, muted: muted)
    }

    public func systemLevel(for uid: String) -> Level? { devices[uid]?.system }

    public mutating func confirmed(_ codec: CodecProfile.Codec, level: Level, for uid: String) {
        guard (0...1).contains(level.volume) else { return }
        var state = devices[uid] ?? State()
        state.codec = codec
        state.direct = level
        save(state, for: uid)
    }

    public mutating func useSystem(for uid: String) {
        guard var state = devices[uid] else { return }
        state.codec = nil
        save(state, for: uid)
    }

    public mutating func rememberSystem(_ level: Level, for uid: String) {
        guard (0...1).contains(level.volume) else { return }
        var state = devices[uid] ?? State()
        state.system = level
        save(state, for: uid)
    }

    private mutating func save(_ state: State, for uid: String) {
        guard !uid.isEmpty, devices[uid] != state else { return }
        devices[uid] = state
        defaults?.set(try? JSONEncoder().encode(devices), forKey: Self.key)
    }
}
