#if DEBUG
import Foundation
import CoreAudio
import GainRT

public func loopbackCheck(_ pid: pid_t, hardware: Bool) throws {
    let inventory = Inventory()
    let key = "com.shiftz300.MixBloom.SilentSource"
    let apps = inventory.apps.filter { $0.id == key }
    guard let route = apps.first?.route, route.processes.count == 1,
          Property(route.processes[0], kAudioProcessPropertyPID).read(pid_t(0)) == pid,
          inventory.outputs.contains(where: { $0.id == route.device && (hardware ? $0.supportsReopenTest : $0.name == "BlackHole 2ch") }) else {
        throw AudioError("SilentSource was not detected on the requested device. Found \(apps.count) test processes, route: \(String(describing: apps.first?.route))")
    }
    let before = defaultOutput.number
    let inputBefore = defaultInput.number
    let buffer = Property(route.device, kAudioDevicePropertyBufferFrameSize)
    let size = buffer.number
    print("Device test: \(Int(route.rate)) Hz, \(size ?? 0) frames")
    let taps = Property(system, kAudioHardwarePropertyTapList)
    let baseline = Set(taps.ids)
    var rule = Rule()
    rule.volume = 0.4
    for _ in 0..<3 {
        let session = try TapSession(Plan(rule, route)!)
        defer { session.close() }
        Thread.sleep(forTimeInterval: 0.45)
        guard session.isRunning && !session.faulted else { throw AudioError("Callback result running=\(session.isRunning) faulted=\(session.faulted)") }
        session.update(0)
        Thread.sleep(forTimeInterval: 0.08)
        guard hardware || (session.marker(false) && session.marker(true)) else {
            throw AudioError("Expected marker missing. Gain: \(session.marker(false)) mute: \(session.marker(true))")
        }
        session.close()
        Thread.sleep(forTimeInterval: 0.12)
        guard before == defaultOutput.number,
              !deviceList.ids.contains(where: { Property($0, kAudioDevicePropertyDeviceUID).string?.hasPrefix("org.mixbloom.tap.") == true }),
              Set(taps.ids).subtracting(baseline).isEmpty else { throw AudioError("Unexpected audio state after teardown") }
        print(hardware ? "PASS physical zero PCM callback and teardown" : "PASS virtual PCM marker, gain, mute, teardown")
    }
    let peer = URL(fileURLWithPath: ".build/BypassPeer.app/Contents/MacOS/BypassPeer")
    let coordinator = AudioCoordinator { _ in }
    try coordinator.verifyIsolation(route, peer, hardware: hardware)
    guard defaultOutput.number == before, defaultInput.number == inputBefore,
          Property(route.device, kAudioDevicePropertyNominalSampleRate).read(0.0) == route.rate,
          buffer.number == size else { throw AudioError("Device config changed") }
    print("PASS input, output, sample rate and buffer size unchanged")
}
#endif
