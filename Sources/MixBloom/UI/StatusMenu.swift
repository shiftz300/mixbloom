import AppKit

@MainActor
func makeStatusMenu(enabled: Bool, target: AnyObject, action: Selector) -> NSMenu {
    let menu = NSMenu()
    // A status item can inherit the wallpaper's menu bar appearance.
    // Use the app's current system appearance for the entire menu instead.
    menu.appearance = NSApp.effectiveAppearance
    menu.autoenablesItems = false
    let row = NSView(frame: NSRect(x: 0, y: 0, width: 186, height: 32))
    row.appearance = menu.appearance
    let label = NSTextField(labelWithString: "MixBloom")
    label.font = .menuFont(ofSize: 0)
    label.sizeToFit()
    label.setFrameOrigin(NSPoint(x: 14, y: (row.bounds.height - label.frame.height) / 2))
    row.addSubview(label)

    let control = NSSwitch()
    control.controlSize = .small
    control.sizeToFit()
    control.state = enabled ? .on : .off
    control.setAccessibilityLabel(label.stringValue)
    control.target = target
    control.action = action
    control.autoresizingMask = [.minXMargin]
    control.setFrameOrigin(NSPoint(x: row.bounds.width - control.frame.width - 14,
                                   y: (row.bounds.height - control.frame.height) / 2))
    row.addSubview(control)

    let item = NSMenuItem()
    item.view = row
    menu.addItem(item)
    menu.addItem(.separator())
    menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
    return menu
}
