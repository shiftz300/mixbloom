import SwiftUI
import BloomCore

// Use the property wrapper even on CLT installations without SwiftUIMacros.
private typealias ViewState<Value> = SwiftUI.State<Value>

private struct HoverButton: ButtonStyle {
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        Surface(configuration: configuration, selected: selected)
    }

    private struct Surface: View {
        let configuration: ButtonStyle.Configuration
        let selected: Bool
        @ViewState private var hovering = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let active = hovering && enabled
            configuration.label
                .frame(minWidth: 24, minHeight: 24)
                .padding(.horizontal, 3)
                .foregroundStyle(selected || active ? .primary : .secondary)
                .background(Color.primary.opacity(configuration.isPressed ? 0.21 :
                    active ? 0.14 : selected ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.10), value: active)
        }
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

    var body: some View {
        let value = drag ?? volume ?? 0
        let silent = muted == true
        HStack(spacing: 9) {
            if muted != nil || volume != nil {
                Button(action: toggle) {
                    Image(systemName: input ? (silent ? "mic.slash.fill" : "mic.fill") :
                          SpeakerSymbol.name(volume: value, muted: silent))
                        .foregroundStyle(silent ? Color.red : .secondary)
                        .frame(width: 20)
                }
                .buttonStyle(HoverButton())
                .disabled(muted == nil)
                .accessibilityLabel(name + (silent ? " 取消静音" : " 静音"))
            }
            if volume != nil {
                Slider(value: Binding(get: { drag ?? value }, set: { drag = $0; adjust($0) }),
                       in: 0...1, onEditingChanged: { if !$0 { drag = nil } })
                    .controlSize(.small)
                    .opacity(silent ? 0.5 : 1)
                    .accessibilityLabel(name + (input ? " 增益" : " 音量"))
                Text("\(Int((value * 100).rounded()))%")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .trailing)
            } else if input {
                Text("固定增益").font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(width: volume != nil ? 184 : nil, alignment: .trailing)
    }
}

struct CodecControls: View {
    @Binding var profile: CodecProfile

    var body: some View {
        let codecs = Picker("编码", selection: $profile.codec) {
            ForEach(CodecProfile.Codec.allCases, id: \.self) { codec in
                Text(codec.title).tag(codec)
            }
        }
        let rates = Picker("采样率", selection: $profile.rate) {
            ForEach(profile.codec.rates, id: \.self) { hz in
                Text(verbatim: String(format: "%g kHz", Double(hz) / 1000)).tag(hz)
            }
        }
        let qualities = Picker("码率", selection: $profile.bitrate) {
            ForEach(profile.bitrates, id: \.self) { rate in
                Text(verbatim: rate == 0 ? "自适应" : "\(rate) kbps").tag(rate)
            }
        }
        codecs
        rates
        qualities
    }
}

// A nil selection is the native system path. Selecting the saved codec
// still starts it, and no checkmark changes until the first media write.
struct CodecActions: View {
    let device: SoundDevice
    let model: AppModel

    var body: some View {
        let stream = model.snapshot?.stream
        let own = stream?.output?.uid == device.uid
        let active = own && stream?.sending == true ? stream?.profile.codec : nil
        let busy = own && active == nil
        let profile = menuProfile
        Picker("编码", selection: Binding(get: { active }, set: { model.chooseCodec(device, $0) })) {
            Text("系统").tag(CodecProfile.Codec?.none)
            ForEach(CodecProfile.Codec.allCases, id: \.self) { codec in
                Text(codec.title).tag(Optional(codec))
            }
        }.pickerStyle(.inline).disabled(busy)
        if busy {
            Button(stream?.closing == true ? "正在恢复…" : "取消连接") { model.audio.stopStream() }
                .disabled(stream?.closing == true)
        } else {
            Text(String(format: "%g kHz", Double(profile.rate) / 1000))
            Picker("\(profile.codec.title) 码率", selection: Binding(get: { profile.bitrate }, set: {
                model.chooseCodec(device, profile.codec, bitrate: $0)
            })) {
                ForEach(profile.bitrates, id: \.self) { rate in
                    Text(verbatim: rate == 0 ? "自适应" : "\(rate) kbps").tag(rate)
                }
            }.pickerStyle(.inline)
        }
    }

    private var menuProfile: CodecProfile {
        if let stream = model.snapshot?.stream, stream.output?.uid == device.uid { return stream.profile }
        var profile = model.profiles[device.uid]
        if let source = model.snapshot?.inventory.clock(for: device) { profile.rate = Int(source.sampleRate) }
        return profile
    }
}

private struct CodecMenu: View {
    let device: SoundDevice
    @Bindable var model: AppModel
    @ViewState private var hovered = false

    var body: some View {
        let stream = model.snapshot?.stream
        let own = stream?.output?.uid == device.uid
        let active = own && stream?.sending == true
        let summary = active ? "发送中 · " + (stream?.codec ?? "") : "切换编码将重连耳机，直通应用保留原输出"
        Menu {
            CodecActions(device: device, model: model)
        } label: {
            Group {
                if own && !active { ProgressView().controlSize(.mini) }
                else { Image(systemName: "slider.horizontal.3") }
            }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(active ? Color.accentColor : hovered ? .primary : .secondary)
                .frame(width: 26, height: 24)
                .background(Color.primary.opacity(hovered ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .frame(width: 26).fixedSize()
        .onHover { hovered = $0 }
        .disabled(model.testing || (stream != nil && !own))
        .help(summary)
        .accessibilityLabel(device.name + " 蓝牙编码")
        .accessibilityValue(summary)
    }
}

private struct DeviceRow: View {
    let battery: HeadsetBattery?
    let device: SoundDevice
    let model: AppModel
    @ViewState private var hovered = false

    var body: some View {
        let showsCodec = device.isBluetooth && !device.isInput
        let direct = model.snapshot?.stream
        let own = showsCodec && direct?.output?.uid == device.uid
        let selected = !device.isInput && direct?.output != nil && direct?.sending == true ? own : device.selected
        HStack(spacing: showsCodec ? 2 : 8) {
            Button { model.audio.control(device, .select) } label: {
                HStack(spacing: 9) {
                    Image(systemName: device.symbol)
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 29, height: 29)
                        .foregroundStyle(selected ? Color.white : .primary)
                        .background(selected ? Color.accentColor : Color.primary.opacity(0.08), in: Circle())
                    VStack(alignment: .leading, spacing: 1) {
                        Text(device.name)
                            .fontWidth(showsCodec ? .condensed : .standard)
                            .lineLimit(1).allowsTightening(true).minimumScaleFactor(0.85).truncationMode(.middle)
                        if let battery {
                            let charge = Int((Double(battery.percent) / 25).rounded()) * 25
                            HStack(spacing: 4) {
                                Image(systemName: "battery.\(charge)percent")
                                Text(verbatim: "\(battery.percent)%").monospacedDigit()
                                if own, let direct, direct.sending { Text(direct.codec).foregroundStyle(Color.accentColor) }
                            }
                            .font(.system(size: 10))
                            .foregroundStyle(battery.percent <= 15 ? Color.red : .secondary)
                            .help(battery.detail)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(battery.detail)
                        } else if own, let direct, direct.sending {
                            Text(direct.codec).font(.caption2).foregroundStyle(Color.accentColor)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .help(device.name + (selected ? " · 当前" : " · 设为") + (device.isInput ? "输入" : "输出"))
            .accessibilityValue(selected ? "已选择" : "")
            if showsCodec {
                CodecMenu(device: device, model: model)
            }
            if own || device.isInput || device.volume != nil || device.muted != nil {
                Level(input: device.isInput, name: device.name, volume: own ? direct?.volume : device.volume,
                      muted: own ? direct?.muted : device.muted,
                      adjust: { model.audio.control(device, .volume($0)) },
                      toggle: { model.audio.control(device, .mute((own ? direct?.muted : device.muted) != true)) })
            }
        }
        .padding(.horizontal, 9).frame(height: 39)
        .background(Color.primary.opacity(hovered ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 8))
        .onHover { hovered = $0 }
    }
}

private struct AppRow: View {
    let app: AudioApp
    let model: AppModel

    var body: some View {
        let rule = model.rules[app.id] ?? Rule()
        let error = model.snapshot?.failures[app.id]
        let stream = model.snapshot?.stream
        HStack(spacing: 9) {
            Image(nsImage: model.icon(app.url)).resizable().frame(width: 28, height: 28)
            Text(app.name).lineLimit(1).truncationMode(.middle).help(app.name)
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
        .padding(.horizontal, 9).frame(height: 39).contentShape(Rectangle())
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
    @ViewState private var input = false
    @ViewState private var batteries: [HeadsetBattery] = []

    private func tab(_ isInput: Bool) -> some View {
        let label = isInput ? "输入" : "输出"
        return Button { input = isInput } label: {
            Image(systemName: isInput ? "mic.fill" : "speaker.wave.2.fill")
                .font(.system(size: 14, weight: .medium)).frame(width: 26, height: 26)
        }
        .buttonStyle(HoverButton(selected: input == isInput))
        .help(label).accessibilityLabel(label)
        .accessibilityAddTraits(input == isInput ? .isSelected : [])
    }

    var body: some View {
        let devices = input ? model.snapshot?.inventory.inputs ?? [] : model.outputs
        let apps = model.snapshot?.inventory.apps ?? []
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 3) {
                tab(false)
                tab(true)
                Spacer()
                Button(action: settings) { Image(systemName: "gearshape").font(.system(size: 15)) }
                    .buttonStyle(HoverButton()).keyboardShortcut(",").help("设置").accessibilityLabel("设置")
            }.padding(.horizontal, 6)
            rows(devices, empty: input ? "无可用输入" : "无可用输出") {
                let battery = $0.isBluetooth ? HeadsetBattery.match(batteries, uid: $0.uid, name: $0.name) : nil
                DeviceRow(battery: battery, device: $0, model: model)
            }.id(input)
            if !input {
                Divider().padding(.vertical, 3)
                Label("应用", systemImage: "square.grid.2x2.fill")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28)
                    .padding(.leading, 9)
                    .accessibilityAddTraits(.isHeader)
                rows(apps, empty: "暂无播放中的应用") { AppRow(app: $0, model: model) }
            }
            if let message = model.notice {
                Button { model.notice = nil } label: {
                    Label(message, systemImage: "xmark.circle").font(.caption).foregroundStyle(.orange)
                }.buttonStyle(HoverButton()).padding(.horizontal, 10)
            }
            Divider().padding(.top, 3)
            HStack {
                Spacer()
                Button { NSApp.terminate(nil) } label: {
                    HStack(spacing: 7) {
                        Text("退出")
                        Text("⌘Q").foregroundStyle(.secondary)
                    }.padding(.horizontal, 4)
                }.buttonStyle(HoverButton()).keyboardShortcut("q")
            }.font(.callout).padding(.horizontal, 5)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 9)
        .padding(.top, 14)
        .padding(.bottom, 6)
        .frame(width: 410).fixedSize(horizontal: false, vertical: true)
        .task(id: model.panelVisible ? model.headphones.map(\.uid) : []) {
            guard model.panelVisible, !model.headphones.isEmpty else { batteries = []; return }
            while !Task.isCancelled {
                let entries = await Task.detached(priority: .utility) { HeadsetBattery.read() }.value
                guard !Task.isCancelled else { return }
                batteries = entries
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    @ViewBuilder private func rows<T: Identifiable, Row: View>(_ items: [T], empty: String,
            @ViewBuilder row: @escaping (T) -> Row) -> some View {
        if items.isEmpty {
            Text(empty).foregroundStyle(.secondary).font(.callout)
                .frame(maxWidth: .infinity).frame(height: 39)
        } else if items.count > 6 {
            ScrollView { VStack(spacing: 0) { ForEach(items, content: row) } }.frame(height: 234)
        } else {
            VStack(spacing: 0) { ForEach(items, content: row) }
        }
    }
}
