import CoreAudio
import Foundation

public enum Control: Sendable {
    case select, volume(Float), mute(Bool)
}

public struct Snapshot: Sendable {
    public let inventory: Inventory
    public let failures: [String: String]
    public let message: String?
}

// Mutable state is confined to queue. UI receives immutable value snapshots.
public final class AudioCoordinator: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.mixbloom.audio", qos: .userInitiated)
    private let deliver: @MainActor @Sendable (Snapshot) -> Void
    private var observers: [Property: AudioObjectPropertyListenerBlock] = [:]
    private var rules = Rules()
    private var sessions: [String: TapSession] = [:]
    private var failed: [String: (Route, String)] = [:]
    private var pending = false
    private var stopped = true
    private var watchdog: DispatchSourceTimer?

    public init(deliver: @escaping @MainActor @Sendable (Snapshot) -> Void) {
        self.deliver = deliver
    }

    public func start(_ values: Rules) {
        queue.async {
            self.rules = values
            self.stopped = false
            self.refresh()
        }
    }

    public func rescan() {
        queue.async { self.refresh() }
    }

    public func setRule(_ id: String, rule: Rule) {
        queue.async {
            self.rules[id] = rule
            self.failed[id] = nil
            if let gain = rule.gain, let session = self.sessions[id] {
                session.update(gain)
            } else {
                if rule.gain == nil { self.remove(id) }
                self.schedule()
            }
        }
    }

    public func control(_ device: SoundDevice, _ control: Control) {
        queue.async {
            guard !self.stopped, Property(device.id, kAudioDevicePropertyDeviceUID).string == device.uid else { return }
            let ok: Bool
            switch control {
            case .select: ok = (device.isInput ? defaultInput : defaultOutput).write(device.id)
            case .mute(let mute):
                ok = Property(device.id, kAudioDevicePropertyMute, device.scope).write(UInt32(mute ? 1 : 0))
            case .volume(let value):
                ok = device.volumeProperty?.write(min(1, max(0, value))) == true
            }
            if ok { self.schedule() } else { self.refresh("设备拒绝了此操作") }
        }
    }

    public func stop() {
        queue.sync {
            stopped = true
            reset()
        }
    }

    private func reset() {
        observe([])
        for key in Array(sessions.keys) { remove(key) }
        failed.removeAll()
        watchdog?.cancel()
        watchdog = nil
    }

    private func remove(_ id: String) {
        sessions.removeValue(forKey: id)?.close()
        if sessions.isEmpty {
            watchdog?.cancel()
            watchdog = nil
        }
    }

    private func schedule() {
        guard !pending, !stopped else { return }
        pending = true
        queue.asyncAfter(deadline: .now() + .milliseconds(55)) {
            self.pending = false
            self.refresh()
        }
    }

    private func observe(_ wanted: Set<Property>) {
        for property in Array(observers.keys) where !wanted.contains(property) {
            var address = property.address
            if let block = observers.removeValue(forKey: property) {
                AudioObjectRemovePropertyListenerBlock(property.object, &address, queue, block)
            }
        }
        for property in wanted where observers[property] == nil {
            var address = property.address
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, !self.stopped else { return }
                if property == restarted { self.reset() }
                self.schedule()
            }
            if AudioObjectHasProperty(property.object, &address),
               AudioObjectAddPropertyListenerBlock(property.object, &address, queue, block) == noErr {
                observers[property] = block
            }
        }
    }

    private func refresh(_ message: String? = nil) {
        guard !stopped else { return }
        let inventory = Inventory()
        observe(inventory.watched)
        var plans: [String: Plan] = [:]
        for app in inventory.apps {
            plans[app.id] = Plan(rules[app.id] ?? Rule(), app.route)
        }
        for (id, session) in sessions where plans[id]?.route != session.route { remove(id) }
        failed = failed.filter { plans[$0.key]?.route == $0.value.0 }
        for (id, plan) in plans where sessions[id] == nil && failed[id] == nil {
            do { sessions[id] = try TapSession(plan) }
            catch { failed[id] = (plan.route, String(describing: error)) }
        }
        if !sessions.isEmpty && watchdog == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(40))
            timer.setEventHandler { [weak self] in self?.checkCallbacks() }
            watchdog = timer
            timer.resume()
        }
        let snapshot = Snapshot(inventory: inventory, failures: failed.mapValues { $0.1 }, message: message)
        Task { @MainActor [deliver] in deliver(snapshot) }
    }

    private func checkCallbacks() {
        var changed = false
        for (id, session) in sessions where session.faulted {
            failed[id] = (session.route, "音频回调中断或格式不符，已恢复直通")
            remove(id)
            changed = true
        }
        if changed { refresh() }
    }
}

#if DEBUG
extension AudioCoordinator {
    func verifyIsolation(_ route: Route, _ peer: URL) throws {
        let sourceID = "com.shiftz300.MixBloom.SilentSource"
        let bypassID = "com.shiftz300.MixBloom.BypassPeer"
        var active = Rule()
        active.volume = 0.4
        var pass = Rule()
        pass.volume = 0.2
        pass.bypass = true
        start([sourceID: active, bypassID: pass])
        defer { stop() }
        Thread.sleep(forTimeInterval: 0.45)
        guard let first = queue.sync(execute: { sessions[sourceID] }) else {
            throw AudioError("Missing test session")
        }
        func verify(_ pid: pid_t?) throws {
            let deadline = DispatchTime.now() + .seconds(3)
            repeat {
                let matches = try queue.sync {
                    let host = Inventory().apps.first { $0.id == bypassID }
                    guard sessions.count == 1, sessions[sourceID] === first, first.isRunning, !first.faulted,
                          first.route == route, first.marker(false), failed.isEmpty else {
                        throw AudioError("Concurrent session changed: count=\(sessions.count), original=\(sessions[sourceID] === first), fault=\(first.faulted), failed=\(failed.count)")
                    }
                    guard let pid else { return host == nil }
                    guard let current = host?.route, let object = current.processes.first else { return false }
                    return current.device == route.device &&
                        Property(object, kAudioProcessPropertyPID).read(pid_t(0)) == pid
                }
                if matches { return }
                Thread.sleep(forTimeInterval: 0.05)
            } while DispatchTime.now() < deadline
            throw AudioError("HAL never reported the expected test peer state (PID \(pid ?? 0))")
        }
        try verify(nil)
        for round in 1...20 {
            let child = Process()
            child.executableURL = peer
            child.arguments = [route.uid]
            try child.run()
            defer { if child.isRunning { child.terminate() } }
            try verify(child.processIdentifier)
            Thread.sleep(forTimeInterval: 0.15)
            try verify(child.processIdentifier)
            child.terminate()
            child.waitUntilExit()
            try verify(nil)
            print("PASS same-device Bypass process reopened, original session preserved #\(round)")
        }
        active.bypass = true
        setRule(sourceID, rule: active)
        guard queue.sync(execute: { sessions.isEmpty }) else { throw AudioError("Bypass left a tap") }
        active.bypass = false
        setRule(sourceID, rule: active)
        Thread.sleep(forTimeInterval: 0.55)
        guard queue.sync(execute: { sessions[sourceID]?.marker(false) == true }) else {
            throw AudioError("Could not restore attenuation")
        }
        print("PASS toggle Bypass, release and restore")
    }
}
#endif
