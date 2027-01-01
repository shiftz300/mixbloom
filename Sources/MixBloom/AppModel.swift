import AppKit
import Observation
import BloomCore
import ServiceManagement
import UniformTypeIdentifiers

@MainActor @Observable final class AppModel {
    private(set) var enabled = UserDefaults.standard.object(forKey: "mixBloomEnabled") as? Bool ?? true

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        enabled = value
        UserDefaults.standard.set(value, forKey: "mixBloomEnabled")
        if !value { cancelRestore(); endTest() }
        notice = nil
        audio.setProcessingEnabled(value)
    }

    var snapshot: Snapshot?
    var directHeadset: StreamStatus? {
        guard enabled, let stream = snapshot?.stream, stream.sending, stream.output != nil else { return nil }
        return stream
    }
    var panelVisible = false
    // Keep the last report across menu openings, but never across connections.
    private(set) var batteries: [String: HeadsetBattery] = [:]
    private(set) var nativeCodecs: [String: SystemCodec] = [:]
    var autoBluetooth = UserDefaults.standard.bool(forKey: "autoBluetooth") {
        didSet { UserDefaults.standard.set(autoBluetooth, forKey: "autoBluetooth") }
    }
    var profiles = CodecProfiles() { didSet { testResult = nil } }
    private var profileUID: String {
        if !testTarget.isEmpty { return testTarget }
        return headphones.count == 1 ? headphones[0].uid : ""
    }
    var profile: CodecProfile {
        get { profiles[profileUID] }
        set { profiles[profileUID] = newValue }
    }
    var testTarget = "" { didSet { testResult = nil } }
    var testing = false
    var testResult: String?
    @ObservationIgnored private var probe: Process?
    @ObservationIgnored private var switcher = BluetoothSwitch()
    @ObservationIgnored private var pendingRestore: Task<Void, Never>?
    @ObservationIgnored private var pendingUID: String?

    func cancelRestore() {
        pendingRestore?.cancel()
        pendingRestore = nil
        pendingUID = nil
    }

    func control(_ device: SoundDevice, _ change: Control) {
        if !device.isInput { cancelRestore() }
        audio.control(device, change)
    }

    // The system removes the native output while we own its AVDTP link.
    // Keep the row and the stop action stable across that transition.
    var outputs: [SoundDevice] {
        var list = snapshot?.inventory.outputs ?? []
        if let pinned = snapshot?.stream?.output, !list.contains(where: { $0.uid == pinned.uid }) {
            list.insert(pinned, at: 0)
        }
        return list
    }

    var headphones: [SoundDevice] { outputs.filter(\.isBluetooth) }

    var systemHeadset: SoundDevice? {
        guard snapshot?.stream == nil,
              let selected = headphones.first(where: \.selected),
              headphones.filter({ $0.name == selected.name }).count == 1 else { return nil }
        return selected
    }

    private var batteryDevices: [SoundDevice] {
        headphones + (snapshot?.inventory.inputs.filter(\.isBluetooth) ?? [])
    }

    func refreshHeadsets() async {
        guard panelVisible, !headphones.isEmpty else { return }
        let selected = systemHeadset
        while !Task.isCancelled && panelVisible {
            let entries = await Task.detached(priority: .utility) { HeadsetBattery.read() }.value
            guard !Task.isCancelled, panelVisible else { return }
            for device in batteryDevices {
                if let battery = HeadsetBattery.match(entries, uid: device.uid, name: device.name),
                   battery != batteries[device.uid] {
                    batteries[device.uid] = battery
                }
            }
            if let selected {
                let link = await Task.detached(priority: .utility) { SystemCodec.read(device: selected.name) }.value
                guard !Task.isCancelled, panelVisible, systemHeadset?.uid == selected.uid else { return }
                if let link, nativeCodecs[selected.uid] != link { nativeCodecs[selected.uid] = link }
            }
            try? await Task.sleep(for: .seconds(selected == nil ? 60 : 15))
        }
    }

    func chooseCodec(_ device: SoundDevice, _ choice: CodecProfile.Codec?, bitrate: Int? = nil) {
        guard enabled, !testing else { return }
        notice = nil
        cancelRestore()
        guard let choice else { audio.stopStream(for: device.uid); return }
        var requested = profiles[device.uid]
        requested.codec = choice
        if let source = snapshot?.inventory.clock(for: device) { requested.rate = Int(source.sampleRate) }
        if let bitrate { requested.bitrate = bitrate }
        audio.selectCodec(requested, for: device)
    }

    func resetBluetooth() {
        cancelRestore()
        snapshot = nil
        batteries.removeAll()
        nativeCodecs.removeAll()
        switcher = BluetoothSwitch()
        testTarget = ""
    }

    private func receive(_ update: Snapshot) {
        let previous = snapshot?.stream
        snapshot = update
        if previous?.sending != true, update.stream?.sending == true { notice = nil }
        if let stream = update.stream, let device = stream.output, stream.sending,
           profiles[device.uid] != stream.profile {
            profiles[device.uid] = stream.profile
        }
        outputChanged?(update.inventory.outputs.first(where: \.selected))
        if let message = update.message { notice = message }
        let ids = Set(headphones.map(\.uid))
        if !batteries.isEmpty {
            let connected = Set(batteryDevices.map(\.uid))
            for uid in batteries.keys where !connected.contains(uid) { batteries[uid] = nil }
        }
        for uid in nativeCodecs.keys where !ids.contains(uid) || uid == update.stream?.deviceUID {
            nativeCodecs[uid] = nil
        }
        if !testTarget.isEmpty && !ids.contains(testTarget) { testTarget = "" }
        let initial = switcher.initial
        let available = enabled && !testing && previous == nil && update.stream == nil
        if !available || pendingUID.map({ !ids.contains($0) }) == true { cancelRestore() }
        guard let uid = switcher.connected(ids, enabled: available, resumeKnown: true) else { return }
        cancelRestore()
        pendingUID = uid
        // HAL may publish a headset before stereo and volume controls are ready.
        // The pinned direct-output row prevents our own handoff from retriggering this.
        pendingRestore = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard let self, enabled, !testing, snapshot?.stream == nil,
                  let device = headphones.first(where: { $0.uid == uid }) else { return }
            pendingUID = nil
            pendingRestore = nil
            audio.headsetConnected(device, preset: profiles[uid], select: autoBluetooth, initial: initial)
        }
    }

    func sendAudio(_ app: AudioApp, to device: SoundDevice) {
        guard enabled, !testing, snapshot?.stream == nil, rules[app.id]?.bypass != true else { return }
        notice = nil
        cancelRestore()
        audio.startStream(app: app, device: device, profile: profiles[device.uid])
    }

    func testCodec() {
        guard enabled, !testing, snapshot?.stream == nil else { return }
        cancelRestore()
        let target = testTarget
        let destination = headphones.first(where: { $0.uid == target })
        guard target.isEmpty || destination != nil else { testResult = "耳机已断开"; return }
        let task = CodecProbe.task(for: destination, profile: profile)
        task.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor in
                guard let self, self.probe === finished else { return }
                self.probe = nil
                self.testing = false
                guard self.testTarget == target else { return }
                self.testResult = status == 0
                    ? (target.isEmpty ? "编码通过" : "已发送静音包")
                    : CodecProbe.failure(status)
            }
        }
        do {
            testResult = nil
            probe = task
            testing = true
            try task.run()
            Task { @MainActor [weak self, weak task] in
                try? await Task.sleep(for: .seconds(20))
                guard let self, let task, self.probe === task else { return }
                self.endTest()
                self.testResult = "测试超时"
            }
        } catch {
            probe = nil
            testing = false
            testResult = "测试组件不可用"
        }
    }

    func endTest() {
        if let probe, probe.isRunning { probe.terminate() }
        probe = nil
        testing = false
    }
    var rules = Preferences.load()
    var login = SMAppService.mainApp.status
    var notice: String?
    @ObservationIgnored private var icons: [URL: NSImage] = [:]
    @ObservationIgnored var outputChanged: ((SoundDevice?) -> Void)?
    @ObservationIgnored lazy var audio = AudioCoordinator { [weak self] update in
        self?.receive(update)
    }

    func update(_ id: String, _ mutate: (inout Rule) -> Void) {
        var rule = rules[id] ?? Rule()
        mutate(&rule)
        rules[id] = rule
        Preferences.save(rules)
        audio.setRule(id, rule: rule)
    }

    func icon(_ url: URL?) -> NSImage {
        guard let url else { return NSImage(systemSymbolName: "app", accessibilityDescription: nil)! }
        if let image = icons[url] { return image }
        let image = NSWorkspace.shared.icon(forFile: url.path)
        if icons.count > 128 { icons.removeAll() }
        icons[url] = image
        return image
    }

    func chooseBypass() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        panel.prompt = "添加"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard let id = Bundle(url: url)?.bundleIdentifier else { continue }
            update(id) { $0.bypass = true }
        }
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            notice = nil
        } catch { notice = error.localizedDescription }
        login = SMAppService.mainApp.status
    }
}
