import SwiftUI
import ServiceManagement
import BloomCore

@MainActor
func makeSettingsWindow(model: AppModel) -> NSWindow {
    let tabs = NSTabViewController()
    tabs.tabStyle = .toolbar
    tabs.canPropagateSelectedChildViewControllerTitle = false
    tabs.transitionOptions = []
    func add<V: View>(_ label: String, _ symbol: String, _ view: V) {
        let host = NSHostingController(rootView: view.frame(width: 414, height: 306))
        host.title = "MixBloom 设置"
        let tab = NSTabViewItem(viewController: host)
        tab.label = label
        tab.image = symbol.isEmpty ? NSApp.applicationIconImage : NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        tabs.addTabViewItem(tab)
    }
    add("通用", "", GeneralSettings(model: model))
    add("蓝牙", "headphones", BluetoothSettings(model: model))
    let window = NSWindow(contentViewController: tabs)
    window.setContentSize(NSSize(width: 414, height: 306))
    window.toolbarStyle = .preference
    return window
}

private struct GeneralSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        let keys = model.rules.keys.filter { model.rules[$0]?.bypass == true }.sorted()
        Form {
            Section {
                Toggle("登录时打开", isOn: Binding(
                    get: { model.login == .enabled || model.login == .requiresApproval },
                    set: model.setLogin))
                if model.login == .requiresApproval {
                    Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() }
                }
                Toggle("菜单栏显示音量", isOn: $model.showVolume)
                    .help("可调音量的输出设备会显示百分比")
                if let error = model.notice { Text(error).foregroundStyle(.orange) }
            }
            Section {
                ForEach(keys, id: \.self) { id in
                    let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
                    HStack {
                        Image(nsImage: model.icon(url)).resizable().frame(width: 22, height: 22)
                        Text(url?.deletingPathExtension().lastPathComponent ?? id).lineLimit(1).help(id)
                        Spacer()
                        Button { model.update(id) { $0.bypass = false } } label: {
                            Image(systemName: "minus.circle")
                        }.buttonStyle(.borderless).accessibilityLabel("移除 " + id)
                    }
                }
                Button(action: model.chooseBypass) { Label("添加应用…", systemImage: "plus") }
                    .help("始终直通，跳过应用调音")
            } header: { Text("直通应用") }
        }
        .formStyle(.grouped)
        .onAppear { model.login = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.login = SMAppService.mainApp.status
        }
    }
}

private struct BluetoothSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Toggle("连接时切换输出", isOn: $model.autoBluetooth)
                .help("蓝牙耳机连接时设为默认输出")
            Section {
                Group {
                    Picker("编码", selection: $model.profile.codec) {
                        ForEach(CodecProfile.Codec.allCases, id: \.self) { codec in
                            Text(codec.title).tag(codec)
                        }
                    }
                    Picker("采样率", selection: $model.profile.rate) {
                        ForEach(model.profile.codec.rates, id: \.self) { hz in
                            Text(verbatim: String(format: "%g kHz", Double(hz) / 1000)).tag(hz)
                        }
                    }
                    Picker("码率", selection: $model.profile.bitrate) {
                        ForEach(model.profile.bitrates, id: \.self) { rate in
                            Text(verbatim: rate == 0 ? "自适应" : "\(rate) kbps").tag(rate)
                        }
                    }
                    if !model.headphones.isEmpty {
                        Picker("测试设备", selection: $model.testTarget) {
                            Text("离线").tag("")
                            ForEach(model.headphones) { device in Text(device.name).tag(device.uid) }
                        }
                    }
                }.disabled(model.testing || model.snapshot?.stream != nil)
                HStack {
                    if let stream = model.snapshot?.stream {
                        Text(stream.deviceName).lineLimit(1)
                        Spacer()
                        Button("停止发送") { model.audio.stopStream() }
                    } else {
                        if model.testing {
                            ProgressView().controlSize(.small)
                        } else if let result = model.testResult {
                            Text(result).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(model.testTarget.isEmpty ? "离线测试" : "发送 1 秒静音") { model.testCodec() }
                            .disabled(model.testing)
                            .help(model.testTarget.isEmpty ? "不连接耳机" : "可能短暂打断播放")
                    }
                }
            } header: {
                Text("蓝牙编码 · 实验").help("右键应用可发送到耳机，需匹配输出采样率")
            }
        }.formStyle(.grouped)
    }
}
