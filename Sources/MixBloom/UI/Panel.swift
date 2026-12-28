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
            } else {
                Text(input ? "固定增益" : "固定音量").font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(width: volume != nil ? 184 : nil, alignment: .trailing)
    }
}

private struct DeviceRow: View {
    let device: SoundDevice
    let model: AppModel
    @ViewState private var hovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button { model.audio.control(device, .select) } label: {
                HStack(spacing: 9) {
                    Image(systemName: device.symbol)
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 29, height: 29)
                        .foregroundStyle(device.selected ? Color.white : .primary)
                        .background(device.selected ? Color.accentColor : Color.primary.opacity(0.08), in: Circle())
                    Text(device.name).lineLimit(1).minimumScaleFactor(0.85).truncationMode(.middle)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .help(device.name + (device.selected ? " · 当前" : " · 设为") + (device.isInput ? "输入" : "输出"))
            .accessibilityValue(device.selected ? "已选择" : "")
            Level(input: device.isInput, name: device.name, volume: device.volume, muted: device.muted,
                  adjust: { model.audio.control(device, .volume($0)) },
                  toggle: { model.audio.control(device, .mute(device.muted != true)) })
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
                Menu("蓝牙发送 · \(model.profile.codec.title)（实验）") {
                    if route.rate != Double(model.profile.rate) {
                        Text("需在设置中选择 \(String(format: "%g", route.rate/1000)) kHz")
                    } else {
                        ForEach(model.headphones) { device in
                            Button(device.name) { model.sendAudio(app, to: device) }
                                .disabled(model.testing)
                        }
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
        let devices = input ? model.snapshot?.inventory.inputs ?? [] : model.snapshot?.inventory.outputs ?? []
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
                DeviceRow(device: $0, model: model)
            }.id(input)
            if !input {
                Divider().padding(.vertical, 3)
                Text("应用").font(.headline).padding(.horizontal, 10)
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
