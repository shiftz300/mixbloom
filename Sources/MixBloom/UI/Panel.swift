import SwiftUI
import BloomCore

// Use the property wrapper even on CLT installations without SwiftUIMacros.
typealias ViewState<Value> = SwiftUI.State<Value>

private struct SoftChange<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: Value

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: value)
    }
}

extension View {
    func softChange<T: Equatable>(_ value: T) -> some View {
        modifier(SoftChange(value: value))
    }
}

private struct HoverButton: ButtonStyle {
    var fullRow = false

    func makeBody(configuration: Configuration) -> some View {
        Surface(configuration: configuration, fullRow: fullRow)
    }

    private struct Surface: View {
        let configuration: ButtonStyle.Configuration
        let fullRow: Bool
        @ViewState private var hovering = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let active = hovering && enabled
            configuration.label
                .frame(minWidth: 24, maxWidth: fullRow ? .infinity : nil,
                       minHeight: 24, alignment: fullRow ? .leading : .center)
                .padding(.horizontal, fullRow ? RowMetrics.inset : 3)
                .foregroundStyle(fullRow || active ? .primary : .secondary)
                .background {
                    RoundedRectangle(cornerRadius: fullRow ? 10 : 6)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.21 :
                            active ? 0.14 : 0))
                        .padding(.horizontal, fullRow ? RowMetrics.highlightInset : 0)
                        .softChange(active)
                        .softChange(configuration.isPressed)
                }
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

enum RowMetrics {
    static let sectionHeader: CGFloat = 27
    static let gap: CGFloat = 5
    static let height: CGFloat = 32
    static let icon: CGFloat = 26
    static let inset: CGFloat = 7
    static let margin = 2 * inset
    // Inset the highlight only, preserving the full hit area and label alignment.
    static let highlightInset: CGFloat = 3
    static let labelGap: CGFloat = 8
    static let headsetLabel: CGFloat = 166
    static let button: CGFloat = 30
    static let slider: CGFloat = 104
    static let percent: CGFloat = 40
    static let levelGap: CGFloat = 6
    static let level = button + slider + percent + 2 * levelGap

    // Measure both lists without mounting a second, hidden set of audio controls.
    @MainActor static func panelWidth(for model: AppModel) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        func width(_ name: String) -> CGFloat {
            (name as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        }
        let fixed = 2 * margin + icon + labelGap
        let stream = model.snapshot?.stream
        var widest: CGFloat = 0
        for device in model.outputs + (model.snapshot?.inventory.inputs ?? []) {
            let codec = model.enabled && device.isBluetooth && !device.isInput
            var line = width(device.name)
            if codec { line = max(line, headsetLabel) + gap + button }
            if device.volume != nil || stream?.output?.uid == device.uid {
                line += gap + level
            } else if device.muted != nil || device.isInput {
                line += gap + button + (device.isInput ? width("固定增益") + levelGap : 0)
            }
            widest = max(widest, line)
        }
        if model.enabled {
            for app in model.snapshot?.inventory.apps ?? [] {
                let stopButton = stream?.appID == app.id ? button + labelGap : 0
                widest = max(widest, width(app.name) + 2 * labelGap + level + stopButton)
            }
        }
        return min(490, max(380, fixed + widest))
    }
}

private struct Level: View {
    var input = false
    let name: String
    let volume: Float?
    let muted: Bool?
    let adjust: (Float) -> Void
    let toggle: () -> Void
    @ViewState private var drag: Float?

    // Scale the system thumb and track together to match the 13 pt speaker.
    private static let sliderScale: CGFloat = 0.8

    var body: some View {
        let value = drag ?? volume ?? 0
        let silent = muted == true
        HStack(spacing: RowMetrics.levelGap) {
            if muted != nil || volume != nil {
                Button(action: toggle) {
                    Image(systemName: input ? (silent ? "mic.slash.fill" : "mic.fill") :
                          SpeakerSymbol.name(volume: value, muted: silent))
                        .foregroundStyle(silent ? Color.red : .secondary)
                        // Keep the cone anchored when the waves or slash change width.
                        .frame(width: 20, height: 20, alignment: input ? .center : .leading)
                        .contentTransition(.identity)
                        .transaction { $0.animation = nil }
                }
                .buttonStyle(HoverButton())
                .disabled(muted == nil)
                .accessibilityLabel(name + (silent ? " 取消静音" : " 静音"))
            }
            if volume != nil {
                Slider(value: Binding(get: { drag ?? value }, set: { drag = $0; adjust($0) }),
                       in: 0...1, onEditingChanged: { if !$0 { drag = nil } })
                    .controlSize(.regular)
                    .frame(width: RowMetrics.slider / Self.sliderScale, height: 24 / Self.sliderScale)
                    .scaleEffect(Self.sliderScale)
                    .frame(width: RowMetrics.slider, height: 24)
                    .accessibilityLabel(name + (input ? " 增益" : " 音量"))
                Text("\(Int((value * 100).rounded()))%")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: RowMetrics.percent, alignment: .trailing)
            } else if input {
                Text("固定增益").font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

private struct HeadsetInfo: View {
    let battery: HeadsetBattery?
    let codec: String?
    let bitrate: Int?

    var body: some View {
        HStack(spacing: 4) {
            if let battery {
                let charge = Int((Double(battery.percent) / 25).rounded()) * 25
                HStack(spacing: 4) {
                    Image(systemName: "battery.\(charge)percent")
                    Text(verbatim: "\(battery.percent)%")
                }
                .foregroundStyle(battery.percent <= 15 ? Color.red : .secondary)
                .help(battery.detail)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(battery.detail)
            }
            if let codec {
                if battery != nil { Text("·") }
                Text(verbatim: codec)
                if let bitrate { Text(verbatim: "\(bitrate) kbps").contentTransition(.numericText()) }
            }
        }
        .font(.system(size: 10).monospacedDigit())
        .foregroundStyle(.secondary)
        .fixedSize()
        .softChange(bitrate)
        .softChange(codec)
        .accessibilityElement(children: .combine)
    }
}

private struct MenuRow: ViewModifier {
    let pointerAtSwitch: NSPoint?
    @ViewState private var hovered = false

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, minHeight: RowMetrics.height, alignment: .leading)
            .padding(.horizontal, RowMetrics.inset)
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.primary.opacity(hovered ? 0.14 : 0))
                    .padding(.horizontal, RowMetrics.highlightInset)
                    .softChange(hovered)
            }
            .onContinuousHover { phase in
                // A resizing panel can move a row under a stationary pointer.
                switch phase {
                case .active: hovered = NSEvent.mouseLocation != pointerAtSwitch
                case .ended: hovered = false
                }
            }
    }
}

private struct DeviceRow: View {
    let battery: HeadsetBattery?
    let device: SoundDevice
    let model: AppModel
    let pointerAtSwitch: NSPoint?
    let nativeCodec: SystemCodec?

    var body: some View {
        let showsCodec = model.enabled && device.isBluetooth && !device.isInput
        let direct = model.snapshot?.stream
        let own = showsCodec && direct?.output?.uid == device.uid
        let transmitting = !device.isInput && direct?.deviceUID == device.uid && direct?.sending == true
        let codec = transmitting ? direct?.codec : nativeCodec?.name
        let bitrate = transmitting ? direct?.bitrate : nativeCodec?.kbps
        let selected = !device.isInput && direct?.output != nil && direct?.sending == true ? own : device.selected
        HStack(spacing: RowMetrics.gap) {
            Button { model.audio.control(device, .select) } label: {
                HStack(spacing: RowMetrics.labelGap) {
                    Image(systemName: device.symbol)
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: RowMetrics.icon, height: RowMetrics.icon)
                        .foregroundStyle(selected ? Color.white : .primary)
                        .background(selected ? Color.accentColor : Color.primary.opacity(0.08), in: Circle())
                        .softChange(selected)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(device.name)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        if battery != nil || codec != nil {
                            HeadsetInfo(battery: battery, codec: codec, bitrate: bitrate)
                                .transition(.opacity)
                        }
                    }
                    // Allow for a full battery, LHDC V5 and a four-digit bitrate.
                    .frame(minWidth: showsCodec ? RowMetrics.headsetLabel : nil, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .help(device.name + (selected ? " · 当前" : " · 设为") + (device.isInput ? "输入" : "输出"))
            .accessibilityValue(selected ? "已选择" : "")
            if showsCodec {
                CodecButton(device: device, model: model)
            }
            if own || device.isInput || device.volume != nil || device.muted != nil {
                Level(input: device.isInput, name: device.name, volume: own ? direct?.volume : device.volume,
                      muted: own ? direct?.muted : device.muted,
                      adjust: { model.audio.control(device, .volume($0)) },
                      toggle: { model.audio.control(device, .mute((own ? direct?.muted : device.muted) != true)) })
            }
        }
        .padding(.vertical, battery != nil || codec != nil ? 1 : 3)
        .modifier(MenuRow(pointerAtSwitch: pointerAtSwitch))
    }
}

private struct AppRow: View {
    let app: AudioApp
    let model: AppModel
    let pointerAtSwitch: NSPoint?

    var body: some View {
        let rule = model.rules[app.id] ?? Rule()
        let error = model.snapshot?.failures[app.id]
        let stream = model.snapshot?.stream
        HStack(spacing: RowMetrics.labelGap) {
            Image(nsImage: model.icon(app.url)).resizable().frame(width: RowMetrics.icon, height: RowMetrics.icon)
            Text(app.name).fixedSize(horizontal: false, vertical: true).help(app.name)
            if let stream, stream.appID == app.id {
                Button { model.audio.stopStream() } label: {
                    Image(systemName: stream.sending ? "headphones" : "ellipsis")
                }.buttonStyle(HoverButton())
                    .help("\(stream.deviceName) · \(stream.codec) · 停止发送")
                    .accessibilityLabel("停止蓝牙发送")
            }
            Spacer(minLength: 0)
            if rule.bypass {
                Button("Bypass") { model.update(app.id) { $0.bypass = false } }
                    .buttonStyle(HoverButton()).help("取消 Bypass 并恢复已保存的音量")
            } else if let error {
                Button {
                    model.update(app.id) { _ in }
                } label: {
                    Label("直通 · 重试", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.callout)
                }.buttonStyle(HoverButton()).help(error)
            } else if app.route == nil {
                Text("暂不可调").foregroundStyle(.secondary).font(.callout)
                    .help("输出不可用、被独占或格式不支持。应用保持直通。")
            } else {
                Level(name: app.name, volume: rule.volume, muted: rule.muted,
                      adjust: { value in model.update(app.id) { $0.volume = value } },
                      toggle: { model.update(app.id) { $0.muted.toggle() } })
            }
        }
        .padding(.vertical, 3)
        .modifier(MenuRow(pointerAtSwitch: pointerAtSwitch))
        .softChange(rule.bypass)
        .softChange(stream?.appID == app.id)
        .contextMenu {
            if stream?.appID == app.id {
                Button("停止蓝牙发送") { model.audio.stopStream() }
                Divider()
            } else if stream == nil, !rule.bypass, let route = app.route, !model.headphones.isEmpty {
                Menu("蓝牙发送（实验）") {
                    ForEach(model.headphones) { device in
                        let profile = model.profiles[device.uid]
                        let compatible = route.rate == Double(profile.rate)
                        let title = compatible ? profile.codec.title : String(format: "需 %g kHz", route.rate / 1000)
                        Button("\(device.name) · \(title)") { model.sendAudio(app, to: device) }
                            .disabled(model.testing || !compatible)
                    }
                }
                Divider()
            }
            Button(rule.bypass ? "取消 Bypass" : "Bypass · 始终直通") {
                model.update(app.id) { $0.bypass.toggle() }
            }
            Button("恢复原音量") { model.update(app.id) { $0.volume = 1; $0.muted = false } }
        }
    }
}

struct Panel: View {
    let model: AppModel
    let settings: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hoveredTab: Bool?
    @ViewState private var input = false
    @ViewState private var indicatorOnInput = false
    @ViewState private var pointerAtSwitch: NSPoint?

    private static let tabWidth: CGFloat = 32

    private var deviceTabs: some View {
        HStack(spacing: 0) {
            tab(false)
            tab(true)
        }
        .background(alignment: .leading) {
            Capsule()
                .fill(.white.opacity(scheme == .dark ? 0.20 : 0.82))
                .frame(width: Self.tabWidth, height: 20)
                .offset(x: indicatorOnInput ? Self.tabWidth : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: indicatorOnInput)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 2)
        .background(Color.primary.opacity(0.075), in: Capsule())
        // Let the window adopt the new tab height before moving the indicator.
        .task(id: input) {
            await Task.yield()
            if !Task.isCancelled { indicatorOnInput = input }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("音频设备")
    }

    private func tab(_ isInput: Bool) -> some View {
        let label = isInput ? "输入" : "输出"
        return Button {
            guard input != isInput else { return }
            pointerAtSwitch = NSEvent.mouseLocation
            input = isInput
        } label: {
            Image(systemName: isInput ? "mic.fill" : "speaker.wave.2.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary.opacity(input == isInput || hoveredTab == isInput ? 1 : 0.72))
                .frame(width: Self.tabWidth, height: 24)
                .contentShape(Rectangle())
        }
        .onHover { inside in
            if inside { hoveredTab = isInput }
            else if hoveredTab == isInput { hoveredTab = nil }
        }
        // Only the capsule slides. The icons stay fixed when the panel resizes.
        .transaction {
            $0.animation = nil
            $0.disablesAnimations = true
        }
        .help(label).accessibilityLabel(label)
        .accessibilityAddTraits(input == isInput ? .isSelected : [])
    }

    var body: some View {
        content
            .frame(width: RowMetrics.panelWidth(for: model))
            .task(id: model.panelVisible ? model.headphones.map(\.uid) + [model.systemHeadset?.uid ?? ""] : []) {
                await model.refreshHeadsets()
            }
    }

    private var tabContent: some View {
        let devices = input ? model.snapshot?.inventory.inputs ?? [] : model.outputs
        let apps = model.snapshot?.inventory.apps ?? []
        return VStack(alignment: .leading, spacing: 0) {
            rows(devices, empty: input ? "无可用输入" : "无可用输出") {
                DeviceRow(battery: model.batteries[$0.uid], device: $0, model: model, pointerAtSwitch: pointerAtSwitch,
                          nativeCodec: !input && $0.uid == model.systemHeadset?.uid ? model.nativeCodecs[$0.uid] : nil)
            }
            if !input && model.enabled {
                sectionDivider.padding(.top, RowMetrics.gap)
                if !apps.isEmpty {
                    Label("应用", systemImage: "square.grid.2x2.fill")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: RowMetrics.icon, height: RowMetrics.sectionHeader)
                        .padding(.leading, RowMetrics.inset)
                        .accessibilityAddTraits(.isHeader)
                }
                rows(apps, empty: "暂无播放中的应用") {
                    AppRow(app: $0, model: model, pointerAtSwitch: pointerAtSwitch)
                }
            }
        }
        .padding(.bottom, !input && model.enabled && apps.isEmpty ? 0 : RowMetrics.gap)
    }

    private var sectionDivider: some View {
        Divider().padding(.horizontal, RowMetrics.inset)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("MixBloom").font(.headline)
                Spacer()
                Toggle("MixBloom", isOn: Binding(get: { model.enabled }, set: { model.setEnabled($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.regular)
            }
            .padding(.horizontal, RowMetrics.inset)
            .padding(.vertical, 9)
            sectionDivider
            deviceTabs
                .padding(.horizontal, RowMetrics.inset)
                .frame(height: RowMetrics.sectionHeader)
                .padding(.top, 6)
                .padding(.bottom, 2)
            tabContent.id(input).transition(.identity)
            if let message = model.notice {
                Button { model.notice = nil } label: {
                    Label(message, systemImage: "xmark.circle").font(.caption).foregroundStyle(.orange)
                }.buttonStyle(HoverButton()).padding(.horizontal, 10).padding(.bottom, RowMetrics.gap)
            }
            sectionDivider
            Button("偏好设置…", action: settings)
                .buttonStyle(HoverButton(fullRow: true))
                .keyboardShortcut(",")
                .padding(.vertical, RowMetrics.gap)
        }
        .buttonStyle(.plain)
        .softChange(model.notice)
        .softChange(model.outputs.map(\.uid))
        .softChange(model.snapshot?.inventory.apps.map(\.id))
        .padding(.horizontal, RowMetrics.inset)
    }

    @ViewBuilder private func rows<T: Identifiable, Row: View>(_ items: [T], empty: String,
            @ViewBuilder row: @escaping (T) -> Row) -> some View {
        if items.isEmpty {
            Text(empty).foregroundStyle(.secondary).font(.callout)
                .frame(maxWidth: .infinity).frame(height: RowMetrics.height)
        } else if items.count > 6 {
            ScrollView { VStack(spacing: 0) { ForEach(items, content: row) } }.frame(height: 6 * RowMetrics.height)
        } else {
            VStack(spacing: 0) { ForEach(items, content: row) }
        }
    }
}
