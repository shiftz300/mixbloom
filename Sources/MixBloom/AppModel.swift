import AppKit
import Observation
import BloomCore
import ServiceManagement
import UniformTypeIdentifiers

@MainActor @Observable final class AppModel {
    var snapshot: Snapshot?
    var panelVisible = false
    var showVolume = UserDefaults.standard.bool(forKey: "showVolume") {
        didSet {
            UserDefaults.standard.set(showVolume, forKey: "showVolume")
            outputChanged?(snapshot?.inventory.outputs.first(where: \.selected))
        }
    }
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

    func chooseCodec(_ device: SoundDevice, _ choice: CodecProfile.Codec?, bitrate: Int? = nil) {
        guard !testing else { return }
        notice = nil
        guard let choice else { audio.stopStream(); return }
        var requested = profiles[device.uid]
        requested.codec = choice
        if let source = snapshot?.inventory.clock(for: device) { requested.rate = Int(source.sampleRate) }
        if let bitrate { requested.bitrate = bitrate }
        audio.selectCodec(requested, for: device)
    }

    func resetBluetooth() {
        switcher = BluetoothSwitch()
        testTarget = ""
    }

    private func receive(_ update: Snapshot) {
        let previous = snapshot?.stream
        snapshot = update
        if let stream = update.stream, let device = stream.output, stream.sending,
           profiles[device.uid] != stream.profile {
            profiles[device.uid] = stream.profile
        }
        outputChanged?(update.inventory.outputs.first(where: \.selected))
        if let message = update.message { notice = message }
        let ids = Set(headphones.map(\.uid))
        if !testTarget.isEmpty && !ids.contains(testTarget) { testTarget = "" }
        if let uid = switcher.connected(ids, enabled: autoBluetooth && previous?.output == nil && update.stream?.output == nil),
           let newDevice = headphones.first(where: { $0.uid == uid && !$0.selected }) {
            audio.control(newDevice, .select)
        }
    }

    func sendAudio(_ app: AudioApp, to device: SoundDevice) {
        guard !testing, snapshot?.stream == nil, rules[app.id]?.bypass != true else { return }
        notice = nil
        audio.startStream(app: app, device: device, profile: profiles[device.uid])
    }

    func testCodec() {
        guard !testing, snapshot?.stream == nil else { return }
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
