import SwiftUI
import AppKit
import BloomCore

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    private let model = AppModel()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private lazy var panel = StatusPanel(model: model) { [weak self] in self?.settings() }
    private var settingsWindow: NSWindow?
    private var currentSymbol = ""
    private var appearanceObserver: NSKeyValueObservation?

    private func refreshIcon() {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let resource = dark ? "MixBloom" : "MixBloomLight"
        guard let url = Bundle.main.url(forResource: resource, withExtension: "icns"),
              let icon = NSImage(contentsOf: url) else { return }
        NSApp.applicationIconImage = icon
    }

    private func displaySpeaker(_ output: SoundDevice?) {
        let stream = model.directHeadset
        let level = stream?.volume ?? output?.volume
        let name = SpeakerSymbol.name(volume: level, muted: stream?.muted ?? output?.muted)
        item.button?.setAccessibilityValue(stream.map {
            $0.deviceName + " " + ($0.muted ? "静音" : "\(Int(($0.volume * 100).rounded()))%")
        })
        item.button?.appearsDisabled = !model.enabled
        guard name != currentSymbol else { return }
        currentSymbol = name
        let symbol = NSImage(systemSymbolName: name, accessibilityDescription: "MixBloom")
        symbol?.isTemplate = true
        item.button?.image = symbol
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--watch-reopen",
           let pid = pid_t(CommandLine.arguments[2]) {
            DispatchQueue.global().async {
                let monitor = AudioCoordinator { _ in }
                do { try monitor.watchReopen(pid: pid, peerID: CommandLine.arguments[3]); exit(0) }
                catch { print("FAIL", error); exit(1) }
            }
            return
        }
        if CommandLine.arguments.count == 3, ["--check-loopback", "--check-hardware"].contains(CommandLine.arguments[1]),
           let pid = pid_t(CommandLine.arguments[2]) {
            DispatchQueue.global().async {
                do { try loopbackCheck(pid, hardware: CommandLine.arguments[1] == "--check-hardware"); exit(0) }
                catch { print("FAIL", error); exit(1) }
            }
            return
        }
        #endif
        refreshIcon()
        appearanceObserver = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.refreshIcon() }
        }
        let button = item.button
        displaySpeaker(nil)
        model.outputChanged = { [weak self] output in self?.displaySpeaker(output) }
        button?.toolTip = "MixBloom"
        button?.target = self
        button?.action = #selector(statusClick(_:))
        button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(waking), name: NSWorkspace.didWakeNotification, object: nil)
        model.audio.start(model.rules, enabled: model.enabled)
        if !UserDefaults.standard.bool(forKey: "permissionsPresented") {
            settings(permissions: true)
        } else if CommandLine.arguments.contains("--settings") {
            settings()
        } else if CommandLine.arguments.contains("--panel") {
            toggle()
        }
    }

    @objc private func sleeping() { panel.dismiss(); stopAudio() }
    @objc private func waking() { model.resetBluetooth(); model.audio.start(model.rules, enabled: model.enabled) }
    @objc private func statusClick(_ button: NSStatusBarButton) {
        guard let event = NSApp.currentEvent,
              event.type == .rightMouseUp || event.modifierFlags.contains(.control) else {
            toggle()
            return
        }
        panel.dismiss()
        let menu = makeStatusMenu(enabled: model.enabled, target: self, action: #selector(changeEnabled(_:)))
        guard let window = button.window else { return }
        let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
        // No status-bar view here: AppKit otherwise applies the bar's tint.
        button.highlight(true)
        defer { button.highlight(false) }
        menu.popUp(positioning: nil, at: NSPoint(x: rect.maxX - menu.size.width, y: rect.minY - 4), in: nil)
    }

    @objc private func changeEnabled(_ sender: NSSwitch) {
        model.setEnabled(sender.state == .on)
    }

    private func toggle() {
        guard let button = item.button else { return }
        if panel.isVisible { panel.dismiss(); return }
        model.audio.rescan()
        panel.show(below: button)
    }

    private func settings(permissions: Bool = false) {
        panel.dismiss()
        if settingsWindow == nil {
            let window = makeSettingsWindow(model: model, permissions: permissions)
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.title = "MixBloom 设置"
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
            refreshIcon()
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !panel.isVisible { toggle() }
        return true
    }

    private func stopAudio() {
        model.cancelRestore()
        model.endTest()
        model.audio.stop()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopAudio()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
}

let app = NSApplication.shared
#if DEBUG
if #available(macOS 14.4, *), CommandLine.arguments.count == 5,
   CommandLine.arguments[1] == "--check-codec-menu" {
    app.setActivationPolicy(.prohibited)
    let args = CommandLine.arguments
    exit(checkCodecMenu(name: args[2], codec: args[3], fixture: args[4]) ? 0 : 1)
}
#endif
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
