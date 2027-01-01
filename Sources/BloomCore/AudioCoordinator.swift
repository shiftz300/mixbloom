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
    private var connectionCheckPending = false
    #if DEBUG
    private var deferredFixture: String?
    private var fixtureOnly: String?
    #endif
    private var stopped = true
    private var processingEnabled = true
    private var watchdog: DispatchSourceTimer?
    private var stream: BluetoothStream?
    private var headsets = HeadsetMemory()
    private var nativeLevels: [String: (level: HeadsetMemory.Level, ready: DispatchTime)] = [:]
    private var clockDeadline: DispatchTime?

    public init(deliver: @escaping @MainActor @Sendable (Snapshot) -> Void) {
        self.deliver = deliver
    }

    public func start(_ values: Rules, enabled: Bool = true) {
        queue.async {
            self.processingEnabled = enabled
            self.rules = values
            self.stopped = false
            self.refresh()
        }
    }

    // Keep HAL observation and native device controls alive. Only a custom
    // LHDC/LDAC sender owns a Bluetooth link that needs handing back.
    public func setProcessingEnabled(_ enabled: Bool) {
        queue.async {
            self.processingEnabled = enabled
            if !enabled {
                self.finishStream()
                self.nativeLevels.removeAll()
            }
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
            let redirected = !rule.bypass && self.stream?.accepts(id, self.sessions[id]?.route) == true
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
            guard !self.stopped else { return }
            if let current = self.stream, current.output != nil, !device.isInput {
                if current.target == device.uid {
                    switch control {
                    case .volume(let gain): current.setLevel(volume: min(1, max(0, gain)))
                    case .mute(let mute): current.setLevel(muted: mute)
                    case .select: return
                    }
                    self.schedule()
                    return
                }
                if case .select = control {
                    self.finishStream()
                }
            }
            guard Property(device.id, kAudioDevicePropertyDeviceUID).string == device.uid else { return }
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
        nativeLevels.removeAll()
        observe([])
        for key in Array(sessions.keys) { remove(key) }
        failed.removeAll()
        watchdog?.cancel()
        watchdog = nil
    }

    private func remove(_ id: String) {
        guard let session = sessions.removeValue(forKey: id) else { return }
        if session.redirected { stream?.detach(id) }
        session.close()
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

    private func connectPending() {
        guard !stopped else { return }
        var waiting = false
        var changed = false
        for (id, session) in sessions where !session.connected {
            #if DEBUG
            if deferredFixture == id { waiting = true; continue }
            #endif
            do {
                if try !session.connectIfReady() { waiting = true }
            } catch {
                failed[id] = (session.route, String(describing: error))
                remove(id)
                changed = true
            }
        }
        if let current = stream, !current.closing {
            for (id, session) in sessions where session.connected && !session.redirected &&
                    rules[id]?.bypass != true && current.accepts(id, session.route) {
                guard session.redirect(true), let reader = session.reader else {
                    finishStream()
                    schedule()
                    return
                }
                current.attach(reader, for: id)
            }
        }
        if changed { schedule() }
        guard waiting, !connectionCheckPending else { return }
        connectionCheckPending = true
        queue.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
            guard let self else { return }
            self.connectionCheckPending = false
            // Look up current sessions, never retain a cancelled or replaced tap.
            self.connectPending()
        }
    }

    private func remember(_ status: StreamStatus?) {
        guard let status, status.sending, let uid = status.output?.uid else { return }
        headsets.confirmed(status.profile.codec, level: .init(volume: status.volume, muted: status.muted), for: uid)
    }

    private func trackNativeLevels(_ inventory: Inventory) {
        var current: [String: (level: HeadsetMemory.Level, ready: DispatchTime)] = [:]
        let now = DispatchTime.now()
        for device in inventory.outputs where device.isBluetooth && device.uid != stream?.target {
            guard let volume = device.volume else { continue }
            let level = HeadsetMemory.Level(volume: volume, muted: device.muted ?? false)
            // A newly published HAL endpoint often starts with a temporary value.
            let previous = nativeLevels[device.uid]
            if let previous, now >= previous.ready, level != previous.level {
                headsets.rememberSystem(level, for: device.uid)
            }
            current[device.uid] = (level, previous?.ready ?? now + .milliseconds(600))
        }
        nativeLevels = current
    }

    private func refresh(_ message: String? = nil) {
        guard !stopped else { return }
        let inventory = Inventory()
        observe(inventory.watched)
        var report = message
        if let current = stream, current.output != nil, !current.closing, current.ready {
            let selected = inventory.outputs.first(where: \.selected)
            if let clock = selected, clock.uid == current.route.uid,
               let channel = clock.stream, clock.sampleRate > 0 {
                clockDeadline = nil
                current.follow(Route(device: clock.id, uid: clock.uid, stream: channel,
                                     rate: clock.sampleRate, processes: []))
            } else if selected == nil || selected?.uid == current.route.uid {
                // HAL may briefly unpublish the clock during a format change.
                if clockDeadline == nil { clockDeadline = .now() + .milliseconds(600) }
                if let deadline = clockDeadline, DispatchTime.now() < deadline {
                    schedule()
                } else {
                    report = "输出时钟不可用，已停止蓝牙发送"
                    finishStream()
                }
            } else {
                report = "输出已变化，已停止蓝牙发送"
                finishStream()
            }
        } else if let current = stream, current.output == nil {
            let source = inventory.apps.first { $0.id == current.appID }
            if source?.route != current.route || rules[current.appID]?.bypass == true ||
                (current.target != nil && !inventory.outputs.contains { $0.uid == current.target && $0.isBluetooth }) {
                finishStream()
            }
        }
        var plans: [String: Plan] = [:]
        for app in inventory.apps where processingEnabled {
            #if DEBUG
            if let fixtureOnly, fixtureOnly != app.id { continue }
            #endif
            let redirected = stream?.accepts(app.id, app.route) == true
            plans[app.id] = Plan(rules[app.id] ?? Rule(), app.route, redirect: redirected)
        }
        for (id, session) in sessions where plans[id]?.route != session.route { remove(id) }
        failed = failed.filter { plans[$0.key]?.route == $0.value.0 }
        for (id, plan) in plans where sessions[id] == nil && failed[id] == nil {
            do { sessions[id] = try TapSession(plan) }
            catch { failed[id] = (plan.route, String(describing: error)) }
        }
        connectPending()
        if let current = stream, current.output == nil, current.ready, let failure = failed[current.appID] {
            report = failure.1
            finishStream()
        }
        if !sessions.isEmpty && watchdog == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(40))
            timer.setEventHandler { [weak self] in self?.checkCallbacks() }
            watchdog = timer
            timer.resume()
        }
        let status = stream?.status
        remember(status)
        if processingEnabled { trackNativeLevels(inventory) }
        let snapshot = Snapshot(inventory: inventory, failures: failed.mapValues { $0.1 }, message: report, stream: status)
        Task { @MainActor [deliver] in deliver(snapshot) }
    }

    public func startStream(app: AudioApp, device: SoundDevice, profile: CodecProfile) {
        queue.async {
            guard !self.stopped, self.processingEnabled, self.stream == nil else { return }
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

    // Recheck the physical endpoint after HAL settles. Never apply an old
    // device ID to another output or displace an active stream.
    public func headsetConnected(_ device: SoundDevice, preset: CodecProfile, select: Bool, initial: Bool) {
        queue.async {
            guard !self.stopped, self.processingEnabled, self.stream == nil else { return }
            let inventory = Inventory()
            guard let live = inventory.outputs.first(where: {
                $0.uid == device.uid && $0.id == device.id && $0.isBluetooth
            }) else { return }
            if let profile = self.headsets.resumeProfile(for: live.uid, preset: preset) {
                self.connectOutput(live, profile)
                return
            }
            if let level = self.headsets.systemLevel(for: live.uid) {
                guard !initial else { return }
                if live.muted != nil && level.muted && live.muted != true {
                    _ = Property(live.id, kAudioDevicePropertyMute, live.scope).write(UInt32(1))
                }
                if let volume = live.volume, abs(volume - level.volume) > 0.001 {
                    _ = live.volumeProperty?.write(level.volume)
                }
            } else if let volume = live.volume {
                self.headsets.rememberSystem(.init(volume: volume, muted: live.muted ?? false), for: live.uid)
            }
            if !initial && select && !live.selected { self.control(live, .select) }
        }
    }

    public func selectCodec(_ profile: CodecProfile, for device: SoundDevice) {
        queue.async {
            guard !self.stopped, self.processingEnabled else { return }
            if let current = self.stream {
                guard current.output?.uid == device.uid, !current.closing else { return }
                let status = current.status
                guard status.profile != profile else { return }
                guard profile.codec.rates.contains(Int(current.route.rate)) else {
                    self.refresh("编码不支持当前采样率")
                    return
                }
                let accepted = current.changeProfile(profile)
                self.refresh(accepted ? nil : "当前连接不支持该编码或采样率")
            } else {
                self.connectOutput(device, profile)
            }
        }
    }

    private func connectOutput(_ requested: SoundDevice, _ profile: CodecProfile) {
        let inventory = Inventory()
        guard let destination = inventory.outputs.first(where: { $0.uid == requested.uid && $0.isBluetooth }),
              let source = inventory.clock(for: destination), let clock = source.stream else {
            refresh("耳机或立体声输出不可用")
            return
        }
        var selected = profile
        selected.rate = Int(source.sampleRate)
        guard selected.rate == Int(source.sampleRate) else {
            refresh("编码不支持当前采样率")
            return
        }
        let route = Route(device: source.id, uid: source.uid, stream: clock, rate: source.rate, processes: [])
        do {
            try beginStream("", route, destination, selected, direct: true)
        } catch { refresh(String(describing: error)) }
    }

    public func stopStream(for requestedUID: String? = nil) {
        queue.async {
            if let requestedUID, let active = self.stream, active.output?.uid != requestedUID { return }
            let uid = requestedUID ?? self.stream?.output?.uid
            self.finishStream()
            if let uid { self.headsets.useSystem(for: uid) }
            self.refresh()
        }
    }

    private func beginStream(_ id: String, _ route: Route, _ output: SoundDevice?, _ profile: CodecProfile,
                             direct: Bool = false) throws {
        let current = try BluetoothStream(appID: id, route: route, device: output, profile: profile, direct: direct)
        if direct, let output {
            let level = headsets.directLevel(for: output.uid, native: output.volume, muted: output.muted ?? false)
            current.setLevel(volume: level.volume, muted: level.muted)
        }
        stream = current
        current.start { [weak self, process = current.child] event in
            self?.queue.async { [weak self] in
                guard let self, let active = self.stream, active.child === process, !active.closing else { return }
                switch event {
                case .changed: self.refresh()
                case .rejected: self.refresh("耳机不支持该码率")
                case .failed(let reason):
                    self.finishStream()
                    self.refresh(reason)
                }
            }
        }
        refresh()
    }

    private func finishStream() {
        clockDeadline = nil
        guard let current = stream else { return }
        if current.closing {
            if stopped { stream = nil }
            return
        }
        remember(current.status)
        current.close()
        for session in sessions.values where session.redirected { _ = session.redirect(false) }
        guard !stopped, current.output != nil, current.child.isRunning else {
            stream = nil
            return
        }
        // Serialize handoff. The old helper owns restoration until it exits.
        waitForRelease(current)
    }

    private func waitForRelease(_ current: BluetoothStream) {
        queue.asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self, process = current.child] in
            guard let self, let current = self.stream, current.child === process, !self.stopped else { return }
            guard !current.child.isRunning else { self.waitForRelease(current); return }
            self.stream = nil
            if current.child.terminationStatus == 15 {
                self.refresh("耳机未恢复立体声，请重新连接")
            } else {
                self.refresh()
            }
        }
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
    public func restrictToSilentSource() {
        queue.sync {
            headsets = HeadsetMemory(nil)
            fixtureOnly = "com.shiftz300.MixBloom.SilentSource"
        }
    }

    public var silentSourceRedirected: Bool {
        queue.sync {
            guard let fixtureOnly else { return false }
            return sessions.count == 1 && sessions[fixtureOnly]?.redirected == true &&
                sessions[fixtureOnly]?.isRunning == true && stream?.sending == true
        }
    }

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

    // Stall one fixture before IOProc start while another is already streaming.
    private func verifyPendingBypass(_ peer: URL, on route: Route, fixture: String,
                                     source: String, original: TapSession) throws {
        let child = Process()
        child.executableURL = peer
        child.arguments = [route.uid]
        try child.run()
        defer {
            queue.sync { deferredFixture = nil }
            if child.isRunning { child.terminate(); child.waitUntilExit() }
        }
        func waitFor(_ label: String, _ predicate: () -> Bool) throws {
            let deadline = DispatchTime.now() + .seconds(3)
            while !queue.sync(execute: predicate) {
                if DispatchTime.now() >= deadline { throw AudioError(label) }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        try waitFor("No second source") {
            Inventory().apps.first { $0.id == fixture }?.route?.device == route.device
        }
        var control = Rule()
        control.volume = 0.6
        queue.sync { deferredFixture = fixture }
        setRule(fixture, rule: control)
        try waitFor("Did not enter readiness wait") { sessions[fixture]?.connected == false }
        // Longer than the entire PCM FIFO at 44.1 kHz. A blocking wait would
        // starve the first application's relay even though the devices match.
        Thread.sleep(forTimeInterval: 0.45)
        control.bypass = true
        setRule(fixture, rule: control)
        try queue.sync {
            deferredFixture = nil
            guard sessions[fixture] == nil, failed[fixture] == nil else {
                throw AudioError("Bypass did not cancel pending start")
            }
        }
        Thread.sleep(forTimeInterval: 0.12)
        guard queue.sync(execute: { sessions[fixture] == nil && sessions[source] === original &&
                    stream?.sending == true && stream?.child.isRunning == true }) else {
            throw AudioError("Late connection or interrupted peer stream")
        }
        print("PASS pending Bypass cancelled without starving Bluetooth")
        control.bypass = false
        setRule(fixture, rule: control)
        try waitFor("Concurrent tap did not start") { sessions[fixture]?.isRunning == true }
        control.muted = true
        setRule(fixture, rule: control)
        try waitFor("Concurrent mute failed") { sessions[fixture]?.marker(true) == true }
        control.bypass = true
        setRule(fixture, rule: control)
        guard queue.sync(execute: { sessions.count == 1 && sessions[source] === original &&
                    stream?.sending == true && failed.isEmpty }) else {
            throw AudioError("Concurrent bypass disturbed stream")
        }
        print("PASS independent gain, mute and Bypass on second application")
    }

    // Reproduce a synchronous audio permission prompt without changing TCC or
    // connecting a headset. Separately pause the offline codec to fill its socket.
    private func verifySenderDuringPrompt(_ codec: CodecProfile.Codec) throws {
        try queue.sync {
            let route = Route(device: 0, uid: "offline", stream: 0, rate: 96000, processes: [])
            var profile = CodecProfile()
            profile.codec = codec
            profile.rate = 96000
            let link = try BluetoothStream(appID: "", route: route, device: nil, profile: profile, direct: true)
            link.start { _ in }
            defer { link.close() }
            let deadline = DispatchTime.now() + .seconds(3)
            while !link.sending && DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            guard let highest = profile.bitrates.last, link.sending, link.status.bitrate == highest else {
                throw AudioError("Adaptive encoder did not start at the highest 96 kHz tier")
            }
            print("PASS \(codec.title) adaptive starts at \(link.status.bitrate ?? 0) kbps")
            if codec == .v5 {
                guard link.child.suspend() else { throw AudioError("Could not pause offline codec") }
                Thread.sleep(forTimeInterval: 4.16)
                let stalled = link.transferredBytes
                guard link.child.resume() else { throw AudioError("Could not resume offline codec") }
                Thread.sleep(forTimeInterval: 0.5)
                let recovered = link.transferredBytes - stalled
                guard (180000...400000).contains(recovered), link.child.isRunning else {
                    throw AudioError("Stalled sender failed to resume at real time: \(recovered) bytes")
                }
                print("PASS same sender resumed after 4.16s backpressure without replaying the gap")
            }
            let pid = link.child.processIdentifier
            var other = profile
            other.codec = codec == .v5 ? .ldac : .v5
            other.rate = profile.rate
            link.changeProfile(other)
            let switched = DispatchTime.now() + .seconds(2)
            while link.status.profile != other && DispatchTime.now() < switched { Thread.sleep(forTimeInterval: 0.01) }
            guard link.status.profile == other, link.child.processIdentifier == pid else {
                throw AudioError("Codec switch replaced sender or failed")
            }
            link.changeProfile(profile)
            let returned = DispatchTime.now() + .seconds(2)
            while link.status.profile != profile && DispatchTime.now() < returned { Thread.sleep(forTimeInterval: 0.01) }
            guard link.status.profile == profile, link.child.processIdentifier == pid else {
                throw AudioError("Return codec switch failed")
            }
            print("PASS codec round trip on same sender")
            let before = link.transferredBytes
            profile.bitrate = highest
            link.changeProfile(profile)
            Thread.sleep(forTimeInterval: 2.25)
            let frames = (link.transferredBytes - before) / 6
            guard frames >= 2 * 96000, link.child.isRunning, link.child.processIdentifier == pid,
                  link.status.profile == profile, link.status.bitrate == profile.bitrate else {
                throw AudioError("Control stall interrupted sender: \(frames) frames")
            }
            print("PASS \(codec.title) 96 kHz kept sending and acknowledged \(profile.bitrate) kbps during 2.25s control stall")
            for rate in [44100, 48000, 96000] {
                profile.rate = rate
                link.follow(Route(device: 0, uid: route.uid, stream: 0, rate: Double(rate), processes: []))
                let end = DispatchTime.now() + .seconds(2)
                while link.status.profile.rate != rate && DispatchTime.now() < end { Thread.sleep(forTimeInterval: 0.01) }
                guard link.status.profile.rate == rate, link.child.isRunning, link.child.processIdentifier == pid,
                      link.status.bitrate == profile.bitrate else {
                    throw AudioError("Sender did not confirm new clock")
                }
            }
            print("PASS offline \(codec.title) 96 → 44.1 → 48 → 96 kHz without restarting the sender")
        }
    }

    func verifyIsolation(_ route: Route, _ peer: URL, hardware: Bool) throws {
        if !hardware {
            for codec in CodecProfile.Codec.allCases { try verifySenderDuringPrompt(codec) }
        }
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
            guard queue.sync(execute: { (stream?.status.bitrate ?? 0) > 0 }) else { throw AudioError("Missing encoder bitrate") }
            if !hardware, codec == .ldac, let selected {
                try verifyPendingBypass(peer, on: route, fixture: bypassID, source: sourceID, original: selected)
            }
            let requested = Int(ProcessInfo.processInfo.environment["MIXBLOOM_SOAK_SECONDS"] ?? "") ?? 0
            let duration = requested > 0 ? min(300, Double(requested)) : 1.2
            let start = DispatchTime.now().uptimeNanoseconds
            let bytes = queue.sync { stream?.transferredBytes ?? 0 }
            if !hardware && codec == .v5 && requested == 0 {
                // Exercise the same stall with a live IOProc and a finite FIFO.
                queue.sync { Thread.sleep(forTimeInterval: duration) }
            } else {
                Thread.sleep(forTimeInterval: duration)
            }
            let total = queue.sync { stream?.transferredBytes ?? 0 }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            let frames = Double(total) / 6 - Double(bytes) / 6
            let delta = abs(frames - elapsed * route.rate)
            // Polling can straddle a hardware block. Require stable throughput,
            // not sample-accurate synchronization with the wall clock.
            guard total > bytes, delta < max(4096, route.rate * 0.10) else {
                throw AudioError("Unexpected PCM throughput: \(frames) frames in \(elapsed)s")
            }
            print("PASS \(codec.title) delivered \(Int(frames)) frames in \(String(format: "%.2f", elapsed))s")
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
        if !hardware {
            let original = Inventory().outputs.filter(\.isBluetooth).map(\.id)
            var profile = CodecProfile()
            profile.rate = Int(route.rate)
            try queue.sync { try beginStream(sourceID, route, nil, profile) }
            setProcessingEnabled(false)
            rescan()
            guard queue.sync(execute: {
                !stopped && !processingEnabled && sessions.isEmpty && stream == nil &&
                !observers.isEmpty && rules[sourceID] == active
            }) else { throw AudioError("Switch failed to release processing and retain rules") }
            setProcessingEnabled(true)
            let deadline = DispatchTime.now() + .seconds(2)
            while !queue.sync(execute: { sessions[sourceID]?.marker(false) == true }) {
                if DispatchTime.now() >= deadline { throw AudioError("Switch failed to restore saved gain") }
                Thread.sleep(forTimeInterval: 0.02)
            }
            guard Inventory().outputs.filter(\.isBluetooth).map(\.id) == original else {
                throw AudioError("Native Bluetooth output changed during processing switch")
            }
            print("PASS processing switch releases custom sender and taps, preserves native outputs and restores gain")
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
        let old = queue.sync { sessions[sourceID] }
        queue.sync { reset(); schedule() }
        Thread.sleep(forTimeInterval: 0.6)
        guard queue.sync(execute: {
            sessions.count == 1 && sessions[sourceID] !== old && sessions[sourceID]?.isRunning == true &&
            (hardware || sessions[sourceID]?.marker(false) == true)
        }) else { throw AudioError("No fresh session after simulated HAL restart") }
        print("PASS simulated HAL restart releases and reapplies gain")
    }
}
#endif
