import SwiftUI
import BloomCore

@MainActor
private final class CodecItem: NSMenuItem {
    let perform: () -> Void

    init(_ title: String, selected: Bool = false, perform: @escaping () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(choose), keyEquivalent: "")
        target = self
        state = selected ? .on : .off
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func choose() { perform() }
}

@MainActor
func makeCodecMenu(device: SoundDevice, model: AppModel) -> NSMenu {
    let menu = NSMenu()
    menu.appearance = NSApp.effectiveAppearance
    menu.autoenablesItems = false
    let stream = model.snapshot?.stream
    let own = stream?.output?.uid == device.uid
    if own, let stream, !stream.sending {
        let item = CodecItem(stream.closing ? "正在恢复…" : "取消连接") {
            guard let current = model.snapshot?.stream, current.output?.uid == device.uid,
                  !current.sending, !current.closing else { return }
            model.audio.stopStream()
        }
        item.isEnabled = !stream.closing
        menu.addItem(item)
        return menu
    }

    let profile = own ? stream?.profile : nil
    func select(_ codec: CodecProfile.Codec?, bitrate: Int? = nil) {
        // Selecting System also cancels a pending or previously failed restore.
        if let codec, codec == profile?.codec, bitrate == nil || bitrate == profile?.bitrate { return }
        guard let current = model.headphones.first(where: { $0.uid == device.uid }),
              model.snapshot?.stream?.output?.uid == stream?.output?.uid,
              model.snapshot?.stream?.profile == stream?.profile,
              model.snapshot?.stream?.sending == stream?.sending else { return }
        model.chooseCodec(current, codec, bitrate: bitrate)
    }
    menu.addItem(CodecItem("系统", selected: profile == nil) { select(nil) })
    for codec in CodecProfile.Codec.allCases {
        let item = CodecItem(codec.title, selected: codec == profile?.codec) { select(codec) }
        menu.addItem(item)
    }
    guard let profile else { return menu }

    func tier(_ value: Int) -> String { value == 0 ? "自适应" : "\(value) kbps" }
    let rates = NSMenu(title: "码率")
    rates.autoenablesItems = false
    for rate in profile.bitrates {
        rates.addItem(CodecItem(tier(rate), selected: rate == profile.bitrate) {
            select(profile.codec, bitrate: rate)
        })
    }
    let frequency = String(format: "%g kHz", Double(profile.rate) / 1000)
    menu.addItem(.separator())
    let item = menu.addItem(withTitle: "\(frequency) · \(tier(profile.bitrate))", action: nil, keyEquivalent: "")
    item.submenu = rates
    item.toolTip = "更改码率，无需重连"
    return menu
}

struct CodecButton: View {
    let device: SoundDevice
    let model: AppModel

    var body: some View {
        let stream = model.snapshot?.stream
        let own = stream?.output?.uid == device.uid
        let busy = own && stream?.sending != true
        Trigger(device: device, model: model, busy: busy, active: own && !busy)
            .frame(width: RowMetrics.button, height: 24)
            .overlay {
                if busy { ProgressView().controlSize(.mini).allowsHitTesting(false) }
            }
            .disabled(model.testing || (stream != nil && !own))
    }

    private struct Trigger: NSViewRepresentable {
        let device: SoundDevice
        let model: AppModel
        let busy: Bool
        let active: Bool

        func makeNSView(context: Context) -> MenuButton {
            let button = MenuButton()
            button.title = ""
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            button.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)
            button.imagePosition = .imageOnly
            button.bezelStyle = .accessoryBar
            button.showsBorderOnlyWhileMouseInside = true
            button.target = button
            button.action = #selector(MenuButton.showMenu)
            button.sendAction(on: .leftMouseDown)
            return button
        }

        func updateNSView(_ button: MenuButton, context: Context) {
            if !context.environment.isEnabled || (button.imagePosition == .noImage) != busy {
                button.trackingMenu?.cancelTracking()
            }
            button.isEnabled = context.environment.isEnabled
            button.setAccessibilityLabel(device.name + " 蓝牙编码")
            button.toolTip = busy ? "连接状态" : "蓝牙编码"
            button.imagePosition = busy ? .noImage : .imageOnly
            button.contentTintColor = active ? .controlAccentColor : .secondaryLabelColor
            button.build = { makeCodecMenu(device: device, model: model) }
        }

        static func dismantleNSView(_ button: MenuButton, coordinator: ()) {
            button.trackingMenu?.cancelTracking()
        }
    }

    final class MenuButton: NSButton {
        var build: (() -> NSMenu)?
        weak var trackingMenu: NSMenu?

        @objc func showMenu() {
            guard let window, let menu = build?(), trackingMenu == nil else { return }
            let rect = window.convertToScreen(convert(bounds, to: nil))
            trackingMenu = menu
            highlight(true)
            defer { highlight(false); trackingMenu = nil }
            menu.popUp(positioning: nil, at: NSPoint(x: rect.maxX - menu.size.width, y: rect.minY - 10), in: nil)
        }
    }
}
