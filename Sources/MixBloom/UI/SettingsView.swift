import SwiftUI
import ServiceManagement
import BloomCore

@MainActor
func makeSettingsWindow(model: AppModel, permissions: Bool) -> NSWindow {
    let host = NSHostingController(rootView: SettingsView(model: model, permissions: permissions))
    return NSWindow(contentViewController: host)
}

private struct SettingsView: View {
    let model: AppModel
    @AppStorage("experimentalOptions") private var experimental = false
    @ViewState private var selection: Tab
    private enum Tab { case general, bluetooth, permissions, experiments }

    init(model: AppModel, permissions: Bool) {
        self.model = model
        _selection = ViewState(initialValue: permissions ? .permissions : .general)
    }

    var body: some View {
        ZStack {
            switch selection {
            case .general: GeneralSettings(model: model, experimental: $experimental)
            case .bluetooth: BluetoothSettings(model: model, testing: false)
            case .permissions: PermissionSettings()
            case .experiments: BluetoothSettings(model: model, testing: true)
            }
        }
        .softChange(selection)
        .padding(.top, 9)
        .padding(5)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .separatorColor)))
        .overlay(alignment: .top) {
            Picker("设置", selection: $selection) {
                Text("通用").tag(Tab.general)
                Text("蓝牙").tag(Tab.bluetooth)
                Text("权限").tag(Tab.permissions)
                if experimental { Text("实验性选项").tag(Tab.experiments) }
            }
            .pickerStyle(.segmented)
            .settingsPicker(width: 304)
            .softChange(experimental)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .offset(y: -12)
        }
        .toggleStyle(.checkbox)
        .padding(14)
        .padding(.top, 12)
        .frame(width: 440, height: 288)
        .onChange(of: experimental) { _, enabled in
            if !enabled {
                if selection == .experiments { selection = .general }
                model.endTest()
                model.testTarget = ""
            }
        }
    }
}

private struct GeneralSettings: View {
    @Bindable var model: AppModel
    @Binding var experimental: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("登录时打开", isOn: Binding(
                    get: { model.login == .enabled || model.login == .requiresApproval },
                    set: { model.setLogin($0) }))
                if model.login == .requiresApproval {
                    Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() }
                        .controlSize(.small)
                }
            }
            Toggle("实验性选项", isOn: $experimental)
            if let error = model.notice {
                Text(error).foregroundStyle(.orange).lineLimit(2).help(error)
            }
            Text("直通应用").padding(.top, 5)
            BypassList(model: model)
        }
        .padding(16)
        .onAppear { model.login = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.login = SMAppService.mainApp.status
        }
    }
}

private struct BypassList: View {
    let model: AppModel
    @ViewState private var selected: String?

    var body: some View {
        let keys = model.rules.keys.filter { model.rules[$0]?.bypass == true }.sorted()
        VStack(spacing: 0) {
            List(keys, id: \.self, selection: $selected) { id in
                let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
                HStack(spacing: 6) {
                    Image(nsImage: model.icon(url)).resizable().frame(width: 16, height: 16)
                    Text(url?.deletingPathExtension().lastPathComponent ?? id)
                        .lineLimit(1).truncationMode(.middle).help(id)
                }
            }
            .listStyle(.plain)
            .accessibilityLabel("直通应用")
            Divider()
            HStack(spacing: 0) {
                Button(action: model.chooseBypass) {
                    Image(systemName: "plus").frame(width: 28, height: 22).contentShape(Rectangle())
                }
                .help("添加应用…").accessibilityLabel("添加应用")
                Divider()
                Button {
                    if let selected { model.update(selected) { $0.bypass = false } }
                } label: {
                    Image(systemName: "minus").frame(width: 28, height: 22).contentShape(Rectangle())
                }
                .disabled(selected == nil)
                .help("移除所选应用").accessibilityLabel("移除所选应用")
                Divider()
                Spacer()
            }
            .frame(height: 22)
            .buttonStyle(.borderless)
        }
        .border(Color(nsColor: .separatorColor))
        .onChange(of: keys) { _, ids in
            if let selected, !ids.contains(selected) { self.selected = nil }
        }
    }
}

private struct BluetoothSettings: View {
    @Bindable var model: AppModel
    let testing: Bool
    @ViewState private var deviceID = ""

    var body: some View {
        let devices = model.headphones
        let uid = devices.count == 1 ? devices[0].uid : deviceID
        let profile = testing ? $model.profile : $model.profiles[uid]
        let busy = model.testing || model.snapshot?.stream != nil
        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 12) {
            if !testing {
                GridRow {
                    Text("输出").frame(width: 52, alignment: .leading)
                    Toggle("连接时自动切换", isOn: $model.autoBluetooth)
                        .help("系统模式下将耳机设为默认输出。LHDC 和 LDAC 会自动恢复。")
                }
            }
            if testing || devices.count > 1 {
                GridRow {
                    Text(testing ? "测试设备" : "设备")
                    Picker("设备", selection: testing ? $model.testTarget : $deviceID) {
                        Text(testing ? "离线" : "默认").tag("")
                        ForEach(devices) { device in
                            Text(device.name).lineLimit(1).tag(device.uid)
                        }
                    }.settingsPicker().disabled(busy)
                }
            }
            GridRow {
                Text("编码")
                Picker("编码", selection: profile.codec) {
                    ForEach(CodecProfile.Codec.allCases, id: \.self) { codec in
                        Text(codec.title).tag(codec)
                    }
                }.settingsPicker()
            }.disabled(busy)
            GridRow {
                Text("采样率")
                Picker("采样率", selection: profile.rate) {
                    ForEach(profile.wrappedValue.codec.rates, id: \.self) { hz in
                        Text(verbatim: String(format: "%g kHz", Double(hz) / 1000)).tag(hz)
                    }
                }.settingsPicker()
            }.disabled(busy)
            GridRow {
                Text("码率")
                Picker("码率", selection: profile.bitrate) {
                    ForEach(profile.wrappedValue.bitrates, id: \.self) { rate in
                        Text(verbatim: rate == 0 ? "自适应" : "\(rate) kbps").tag(rate)
                    }
                }.settingsPicker()
            }.disabled(busy)
            if testing {
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    testActions.frame(width: 268)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 22).padding(.vertical, 18)
        .onChange(of: devices.map(\.uid)) { _, ids in
            if !ids.contains(deviceID) { deviceID = "" }
        }
    }

    private var testActions: some View {
        HStack {
            if let stream = model.snapshot?.stream {
                Text(stream.deviceName).lineLimit(1).help(stream.deviceName)
                Spacer()
                Button("停止发送") { model.audio.stopStream() }
            } else {
                if model.testing {
                    ProgressView().controlSize(.small)
                } else if let result = model.testResult {
                    Text(result).foregroundStyle(.secondary).lineLimit(2).help(result)
                }
                Spacer()
                Button(model.testTarget.isEmpty ? "离线测试" : "发送 1 秒静音") { model.testCodec() }
                    .disabled(!model.enabled || model.testing)
                    .help(model.testTarget.isEmpty ? "不连接耳机" : "可能短暂打断播放")
            }
        }
    }
}

private extension View {
    @ViewBuilder func settingsPicker(width: CGFloat = 268) -> some View {
        if #available(macOS 26, *) {
            labelsHidden().buttonSizing(.flexible).frame(width: width)
        } else {
            labelsHidden().frame(width: width)
        }
    }
}
