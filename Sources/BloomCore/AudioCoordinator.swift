import CoreAudio
import Foundation

public enum Control: Sendable {
    case select, volume(Float), mute(Bool)
}

public struct Snapshot: Sendable {
    public let inventory: Inventory
    public let failures: [String: String]
    public let message: String?
    public let stream: StreamStatus?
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
    private var stream: BluetoothStream?
    private var transferTimer: DispatchSourceTimer?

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
            if rule.bypass && self.stream?.appID == id { self.finishStream() }
            let redirected = self.stream?.appID == id && self.stream?.ready == true
            if let session = self.sessions[id], redirected || rule.gain != nil {
                session.update(rule.gain ?? 1)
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
        finishStream()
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
        if let current = stream {
            let source = inventory.apps.first { $0.id == current.appID }
            if source?.route != current.route || rules[current.appID]?.bypass == true ||
                (current.target != nil && !inventory.outputs.contains { $0.uid == current.target && $0.isBluetooth }) {
                finishStream()
            }
        }
        var plans: [String: Plan] = [:]
        for app in inventory.apps {
            let redirected = stream?.appID == app.id && stream?.ready == true
            plans[app.id] = Plan(rules[app.id] ?? Rule(), app.route, redirect: redirected)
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
        let snapshot = Snapshot(inventory: inventory, failures: failed.mapValues { $0.1 }, message: message, stream: stream?.status)
        Task { @MainActor [deliver] in deliver(snapshot) }
    }

    public func startStream(app: AudioApp, device: SoundDevice, profile: CodecProfile) {
        queue.async {
            guard !self.stopped, self.stream == nil else { return }
            let inventory = Inventory()
            guard let route = app.route,
                  inventory.apps.first(where: { $0.id == app.id })?.route == route,
                  self.rules[app.id]?.bypass != true,
                  let destination = inventory.outputs.first(where: { $0.uid == device.uid && $0.isBluetooth }),
                  destination.name != "--offline" else {
                self.refresh("应用或耳机已不可用")
                return
            }
            do { try self.beginStream(app.id, route, destination, profile) }
            catch { self.refresh(String(describing: error)) }
        }
    }

    public func stopStream() {
        queue.async {
            self.finishStream()
            self.refresh()
        }
    }

    private func beginStream(_ id: String, _ route: Route, _ output: SoundDevice?, _ profile: CodecProfile) throws {
        let current = try BluetoothStream(appID: id, route: route, device: output, profile: profile)
        stream = current
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(40))
        timer.setEventHandler { [weak self, weak current] in
            guard let self, let current, self.stream === current else { return }
            do {
                let wasReady = current.ready
                let wasSending = current.sending
                try current.poll()
                guard current.ready else { return }
                if !wasReady {
                    self.refresh()
                    guard self.stream === current else { return }
                    guard let session = self.sessions[id], session.redirect(true) else {
                        throw AudioError("无法建立应用音频通道")
                    }
                    self.transferTimer?.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
                }
                guard let session = self.sessions[id] else { throw AudioError("应用已停止输出") }
                try current.pump(session)
                if current.sending != wasSending { self.refresh() }
            } catch {
                self.finishStream()
                self.refresh(String(describing: error))
            }
        }
        transferTimer = timer
        timer.resume()
        refresh()
    }

    private func finishStream() {
        guard let current = stream else { return }
        transferTimer?.cancel()
        transferTimer = nil
        _ = sessions[current.appID]?.redirect(false)
        current.close()
        stream = nil
    }

    private func checkCallbacks() {
        var changed = false
        for (id, session) in sessions where session.faulted {
            if stream?.appID == id { finishStream() }
            failed[id] = (session.route, "音频回调中断或格式不符，已恢复直通")
            remove(id)
            changed = true
        }
        if changed { refresh() }
    }
}

#if DEBUG
extension AudioCoordinator {
    // Manual acceptance harness. Only the isolated fixture can be captured.
    public func watchReopen(pid: pid_t, peerID: String) throws {
        let sourceID = "com.shiftz300.MixBloom.SilentSource"
        guard let route = Inventory().apps.first(where: { $0.id == sourceID })?.route,
              route.processes.count == 1,
              Property(route.processes[0], kAudioProcessPropertyPID).read(pid_t(0)) == pid,
              peerID != sourceID else { throw AudioError("Missing dedicated test process") }
        var rule = Rule()
        rule.volume = 0.4
        var peer = Rule()
        peer.bypass = true
        peer.volume = 0.2
        start([sourceID: rule, peerID: peer])
        defer { stop() }
        let started = Date()
        var previous = ""
        var first: TapSession?
        var changes = 0
        let stopFile = ".build/integration/stop-watch"
        while Date().timeIntervalSince(started) < 900 && !FileManager.default.fileExists(atPath: stopFile) {
            let signal = try queue.sync { () -> String in
                guard sessions[peerID] == nil else { throw AudioError("Unexpected peer tap") }
                let inventory = Inventory()
                let app = inventory.apps.first { $0.id == peerID }
                let endpoint = app?.route
                let state = app == nil ? "idle" : (endpoint?.device == route.device ? "same" : "other")
                let device = inventory.outputs.first { $0.id == route.device }
                let buffer = Property(route.device, kAudioDevicePropertyBufferFrameSize).number ?? 0
                let session = sessions[sourceID]
                if let session, first !== session {
                    changes += 1
                    first = session
                }
                return "peer=\(state) tap=\(session?.isRunning == true ? "running" : "inactive") generation=\(changes) hz=\(Int(device?.rate ?? 0)) frames=\(buffer)"
            }
            if signal != previous {
                let line = String(format: "%.2f ", Date().timeIntervalSince(started)) + signal + "\n"
                FileHandle.standardOutput.write(Data(line.utf8))
                previous = signal
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    func verifyIsolation(_ route: Route, _ peer: URL, hardware: Bool) throws {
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
                          first.route == route, hardware || first.marker(false), failed.isEmpty else {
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
        if hardware {
            let child = Process()
            child.executableURL = peer
            child.arguments = [String(route.device), "mixbloom"]
            try child.run()
            defer { if child.isRunning { child.terminate() } }
            var seen = false
            while child.isRunning {
                try queue.sync {
                    if let peerRoute = Inventory().apps.first(where: { $0.id == bypassID })?.route,
                       peerRoute.device == route.device { seen = true }
                    guard sessions.count == 1, sessions[sourceID] === first, !first.faulted else {
                        throw AudioError("Peer restart affected the original session")
                    }
                }
                Thread.sleep(forTimeInterval: 0.04)
            }
            child.waitUntilExit()
            guard child.terminationStatus == 0, seen else { throw AudioError("Reopen test failed") }
            try verify(nil)
            print("PASS 20 hardware restarts with the same live session")
        } else {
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
        }
        active.bypass = true
        setRule(sourceID, rule: active)
        guard queue.sync(execute: { sessions.isEmpty }) else { throw AudioError("Bypass left a tap") }
        active.bypass = false
        setRule(sourceID, rule: active)
        Thread.sleep(forTimeInterval: 0.55)
        guard queue.sync(execute: { hardware ? sessions[sourceID]?.isRunning == true : sessions[sourceID]?.marker(false) == true }) else {
            throw AudioError("Could not restore attenuation")
        }
        print("PASS toggle Bypass, release and restore")

        // Test only the fixture. No headset, no destination outside this machine.
        let selected = queue.sync { sessions[sourceID] }
        for codec in CodecProfile.Codec.allCases {
            var profile = CodecProfile()
            profile.codec = codec
            profile.rate = Int(route.rate)
            guard route.rate == Double(profile.rate) else { continue }
            try queue.sync { try beginStream(sourceID, route, nil, profile) }
            let deadline = DispatchTime.now() + .seconds(4)
            while queue.sync(execute: { stream != nil && stream?.sending == false }) && DispatchTime.now() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            guard queue.sync(execute: { stream?.sending == true }) else { throw AudioError("Missing encoder ACK") }
            Thread.sleep(forTimeInterval: 1.2)
            guard queue.sync(execute: { stream?.child.isRunning == true && sessions[sourceID] === selected }) else {
                throw AudioError("Stream lost or original session rebuilt")
            }
            if codec == .v5 {
                queue.sync { stream?.child.terminate() }
            } else {
                stopStream()
            }
            Thread.sleep(forTimeInterval: 0.32)
            guard queue.sync(execute: { stream == nil && sessions[sourceID] === selected && selected?.isRunning == true }) else {
                throw AudioError("Did not restore local playback")
            }
            print("PASS \(codec.title) live PCM → encoder → offline sink, original session retained")
        }
        active.volume = 1
        setRule(sourceID, rule: active)
        guard queue.sync(execute: { sessions.isEmpty }) else { throw AudioError("Unity left a tap") }
        print("PASS 100% tears down tap")
        active.volume = 0.4
        setRule(sourceID, rule: active)
        Thread.sleep(forTimeInterval: 0.55)
        guard queue.sync(execute: { sessions[sourceID]?.isRunning == true }) else { throw AudioError("No restored tap") }
        stop()
        start([sourceID: active, bypassID: pass])
        Thread.sleep(forTimeInterval: 0.55)
        guard queue.sync(execute: { sessions.count == 1 && sessions[sourceID]?.isRunning == true }) else {
            throw AudioError("No tap after restarting the coordinator")
        }
        print("PASS coordinator stop and restart with saved rules")
    }
}
#endif
