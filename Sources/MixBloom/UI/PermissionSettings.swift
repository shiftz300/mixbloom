import SwiftUI
import CoreBluetooth

struct PermissionSettings: View {
    @AppStorage("permissionsPresented") private var presented = false
    @ViewState private var bluetooth = BluetoothAccess()
    @ViewState private var busy = false
    @ViewState private var audioFailed = false
    @ViewState private var audioRequested = false

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                description("系统音频录制", audioFailed ? "请检查录屏与系统录音" : "应用音量")
                Spacer()
                if audioRequested {
                    Button("管理…") { openPrivacy("ScreenCapture") }
                        .help("在系统设置中确认录制权限")
                } else {
                    Button("授权…") { Task { await requestAudio(manual: true) } }
                        .help("请求系统音频录制权限")
                }
            }
            Divider()
            HStack {
                description("蓝牙", "LHDC V5 / LDAC")
                Spacer()
                switch bluetooth.status {
                case .allowedAlways:
                    Label("已允许", systemImage: "checkmark").foregroundStyle(.secondary)
                case .notDetermined:
                    Button("请求…") { bluetooth.request() }
                default:
                    Button("系统设置…") { openPrivacy("Bluetooth") }
                }
            }
        }
        .disabled(busy)
        .padding(.horizontal, 22).padding(.vertical, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task {
            guard !presented else { return }
            presented = true
            await requestAudio(manual: false)
            if !Task.isCancelled { bluetooth.request() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            bluetooth.refresh()
        }
    }

    private func requestAudio(manual: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        // Starting the tap can succeed even when macOS returns silence.
        // Offer a settings fallback without claiming the user granted access.
        audioFailed = await Task.detached { requestAudioPermission() }.value != noErr
        if manual { audioRequested = true }
    }

    private func description(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
            NSWorkspace.shared.open(url)
        }
    }
}

@MainActor @Observable private final class BluetoothAccess: NSObject, CBCentralManagerDelegate {
    private(set) var status = CBManager.authorization
    @ObservationIgnored private var central: CBCentralManager?

    func request() {
        refresh()
        guard status == .notDetermined, central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionShowPowerAlertKey: false])
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor [weak self] in self?.refresh() }
    }

    func refresh() {
        status = CBManager.authorization
        if status != .notDetermined { central = nil }
    }
}
