import SwiftUI
import AppKit
import BloomCore

@MainActor final class Delegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = AppModel()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private var settingsWindow: NSWindow?
    private var currentSymbol = ""
    private var appearanceObserver: NSKeyValueObservation?

    private func refreshIcon() {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let resource = dark ? "MixBloom" : "MixBloomLight"
        guard let url = Bundle.main.url(forResource: resource, withExtension: "icns"),
              let icon = NSImage(contentsOf: url) else { return }
        NSApp.applicationIconImage = icon
        if let tabs = settingsWindow?.contentViewController as? NSTabViewController {
            tabs.tabViewItems.first?.image = icon
            settingsWindow?.toolbar?.items.first(where: { $0.label == "通用" })?.image = icon
        }
    }

    private func displaySpeaker(_ output: SoundDevice?) {
        let stream = model.snapshot?.stream
        let direct = stream?.output != nil && stream?.sending == true
        let level = direct ? stream?.volume : output?.volume
        let name = SpeakerSymbol.name(volume: level, muted: direct ? stream?.muted : output?.muted)
        let volume = model.showVolume ? level : nil
        let title = volume.map { " \(Int(($0 * 100).rounded()))%" } ?? ""
        item.length = title.isEmpty ? NSStatusItem.squareLength : NSStatusItem.variableLength
        item.button?.title = title
        item.button?.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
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
        button?.action = #selector(toggle)
        let host = NSHostingController(rootView: Panel(model: model) { [weak self] in self?.settings() })
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.behavior = .transient
        popover.delegate = self
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(waking), name: NSWorkspace.didWakeNotification, object: nil)
        model.audio.start(model.rules)
        if CommandLine.arguments.contains("--panel") { toggle() }
        if CommandLine.arguments.contains("--settings") { settings() }
    }

    func popoverWillShow(_ notification: Notification) { model.panelVisible = true }
    func popoverDidClose(_ notification: Notification) { model.panelVisible = false }

    @objc private func sleeping() { model.endTest(); model.audio.stop() }
    @objc private func waking() { model.resetBluetooth(); model.audio.start(model.rules) }
    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        model.audio.rescan()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func settings() {
        popover.performClose(nil)
        if settingsWindow == nil {
            let window = makeSettingsWindow(model: model)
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
        if !popover.isShown { toggle() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.endTest()
        model.audio.stop()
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
