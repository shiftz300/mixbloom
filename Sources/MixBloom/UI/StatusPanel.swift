import AppKit
import SwiftUI

// The trailing edge stays under the status item, even when the content resizes.
@MainActor final class StatusPanel: NSPanel {
    private let model: AppModel
    private var anchor: NSPoint?
    private var limits = NSRect.zero
    private var host: NSView!

    override var canBecomeKey: Bool { true }

    init(model: AppModel, settings: @escaping () -> Void) {
        self.model = model
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .statusBar
        collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true

        let panel = Panel(model: model, settings: settings)
            .fixedSize()
            .onGeometryChange(for: CGSize.self, of: { $0.size }) { [weak self] size in
                self?.place(size)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        let content = NSHostingView(rootView: panel)
        content.sizingOptions = [.intrinsicContentSize]
        host = content
        let surface: NSView
        let radius: CGFloat
        if #available(macOS 26, *) {
            radius = 18
            let glass = NSGlassEffectView()
            glass.cornerRadius = radius
            glass.contentView = content
            surface = glass
        } else {
            radius = 14
            let material = NSVisualEffectView()
            material.material = .popover
            material.state = .active
            content.autoresizingMask = [.width, .height]
            material.addSubview(content)
            surface = material
        }
        // Clip the whole backing layer so the window shadow follows the glass.
        surface.wantsLayer = true
        surface.layer?.cornerCurve = .continuous
        surface.layer?.cornerRadius = radius
        surface.layer?.masksToBounds = true
        contentView = surface
        // SwiftUI supplies the full size. Do not apply the window's height
        // delta again to a root view already laid out for the new tab.
        surface.autoresizingMask = []
    }

    func show(below button: NSButton) {
        guard let window = button.window, let screen = window.screen else { return }
        let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
        limits = screen.visibleFrame.insetBy(dx: 6, dy: 0)
        anchor = NSPoint(x: min(rect.maxX, limits.maxX), y: min(rect.minY, limits.maxY) - 4)
        animationBehavior = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .none : .utilityWindow
        model.panelVisible = true
        place(host.fittingSize)
        makeKeyAndOrderFront(nil)
    }

    private func place(_ size: CGSize) {
        guard let anchor, size.width > 0, size.height > 0 else { return }
        let next = NSRect(x: max(limits.minX, anchor.x - size.width),
                          y: anchor.y - size.height, width: size.width, height: size.height)
        // Update geometry synchronously and let AppKit draw at the end of
        // this layout pass. A queued resize can show the new tab at the old height.
        guard frame != next || contentView?.frame.size != size else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            contentView?.setFrameSize(size)
            setFrame(next, display: true, animate: false)
        }
    }

    func dismiss() {
        guard anchor != nil else { return }
        anchor = nil
        model.panelVisible = false
        orderOut(nil)
    }

    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }
}
