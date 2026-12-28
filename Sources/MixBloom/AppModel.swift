import AppKit
import Observation
import BloomCore
import ServiceManagement
import UniformTypeIdentifiers

@MainActor @Observable final class AppModel {
    var snapshot: Snapshot?
    var showVolume = UserDefaults.standard.bool(forKey: "showVolume") {
        didSet {
            UserDefaults.standard.set(showVolume, forKey: "showVolume")
            outputChanged?(snapshot?.inventory.outputs.first(where: \.selected))
        }
    }
    var autoBluetooth = UserDefaults.standard.bool(forKey: "autoBluetooth") {
        didSet { UserDefaults.standard.set(autoBluetooth, forKey: "autoBluetooth") }
    }
    var profile = CodecProfile.load() {
        didSet { profile.save(); testResult = nil }
    }
    var testTarget = "" { didSet { testResult = nil } }
    var testing = false
    var testResult: String?
    @ObservationIgnored private var probe: Process?
    @ObservationIgnored private var switcher = BluetoothSwitch()

    var headphones: [SoundDevice] {
        snapshot?.inventory.outputs.filter(\.isBluetooth) ?? []
    }

    func resetBluetooth() {
        switcher = BluetoothSwitch()
        testTarget = ""
    }

    private func receive(_ update: Snapshot) {
        snapshot = update
        outputChanged?(update.inventory.outputs.first(where: \.selected))
        if let message = update.message { notice = message }
        let ids = Set(headphones.map(\.uid))
        if !testTarget.isEmpty && !ids.contains(testTarget) { testTarget = "" }
        if let uid = switcher.connected(ids, enabled: autoBluetooth),
           let newDevice = headphones.first(where: { $0.uid == uid && !$0.selected }) {
            audio.control(newDevice, .select)
        }
    }

    func sendAudio(_ app: AudioApp, to device: SoundDevice) {
        guard !testing, snapshot?.stream == nil, rules[app.id]?.bypass != true else { return }
        notice = nil
        audio.startStream(app: app, device: device, profile: profile)
    }

    func testCodec() {
        guard !testing, snapshot?.stream == nil else { return }
        let target = testTarget
        let destination = headphones.first(where: { $0.uid == target })
        guard target.isEmpty || destination != nil else { testResult = "耳机已断开"; return }
        let task = Process()
        task.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/CodecProbe.app/Contents/MacOS/CodecProbe")
        task.arguments = [destination?.name ?? "--offline"] + profile.arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor in
                guard let self, self.probe === finished else { return }
                self.probe = nil
                self.testing = false
                guard self.testTarget == target else { return }
                switch status {
                case 0: self.testResult = target.isEmpty ? "编码通过" : "已发送静音包"
                case 3: self.testResult = "耳机不可用"
                case 4: self.testResult = "耳机忙或不支持"
                default: self.testResult = "测试失败"
                }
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
