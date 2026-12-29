#if DEBUG
import AppKit
import BloomCore

// Explicit hardware test only. Use the actual AppKit menu, isolated preferences
// and a zero PCM fixture. The coordinator excludes every other client.
@available(macOS 14.4, *)
@MainActor
func checkCodecMenu(name: String, codec: String, fixture: String) -> Bool {
    guard let choice = CodecProfile.Codec(rawValue: codec) else { return false }
    let model = AppModel()
    let suite = "MixBloom.verify." + UUID().uuidString
    guard let prefs = UserDefaults(suiteName: suite) else { return false }
    defer { prefs.removePersistentDomain(forName: suite) }
    model.profiles = CodecProfiles(prefs)
    model.audio.restrictToSilentSource()
    model.audio.start([:])
    defer { model.audio.stop() }
    func run(_ time: Double) { RunLoop.main.run(until: Date().addingTimeInterval(time)) }
    func wait(_ timeout: Double, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !done() && Date() < end {
            run(0.1)
            if let notice = model.notice { print("FAIL", notice); return false }
        }
        return done()
    }
    guard wait(2, until: { model.snapshot != nil }),
          model.headphones.filter({ $0.name == name }).count == 1,
          let device = model.headphones.first(where: { $0.name == name }),
          let source = model.snapshot?.inventory.clock(for: device),
          source.supportsReopenTest else { return false }
    let job = Process()
    job.executableURL = URL(fileURLWithPath: fixture)
    job.arguments = [source.uid, String(Int(source.sampleRate))]
    do { try job.run() } catch { return false }
    defer { if job.isRunning { job.terminate() } }
    run(0.8)
    func select(_ title: String) -> Bool {
        let menu = makeCodecMenu(device: device, model: model)
        let menus = [menu] + menu.items.compactMap(\.submenu)
        guard let owner = menus.first(where: { $0.item(withTitle: title)?.isEnabled == true }) else { return false }
        owner.performActionForItem(at: owner.indexOfItem(withTitle: title))
        print("SELECT", title)
        return true
    }
    guard job.isRunning, select(choice.title) else { return false }
    var passed = wait(60) { model.audio.silentSourceRedirected }
    if passed {
        if choice == .v5 {
            passed = select("自适应") && wait(3) { model.snapshot?.stream?.profile.bitrate == 0 }
        }
        run(8)
        passed = passed && model.audio.silentSourceRedirected && model.headphones.contains { $0.uid == device.uid }
        var rule = Rule()
        rule.bypass = true
        model.audio.setRule("com.shiftz300.MixBloom.SilentSource", rule: rule)
        run(0.3)
        passed = passed && !model.audio.silentSourceRedirected
        rule.bypass = false
        model.audio.setRule("com.shiftz300.MixBloom.SilentSource", rule: rule)
        passed = passed && wait(2) { model.audio.silentSourceRedirected }
        let quality = choice == .ldac ? model.profiles[device.uid].bitrates[1] : 320
        passed = passed && select("\(quality) kbps") && wait(3) {
            model.audio.silentSourceRedirected && model.snapshot?.stream?.profile.bitrate == quality &&
                model.snapshot?.stream?.bitrate == quality
        }
        run(2)
        passed = passed && model.audio.silentSourceRedirected && select("系统")
    }
    if !passed {
        if let message = model.notice { print("FAIL before handoff", message) }
        model.audio.stopStream()
    }
    model.notice = nil
    run(0.3)
    let restored = wait(40) {
        model.snapshot?.stream == nil && model.snapshot?.inventory.outputs.contains(where: { $0.uid == device.uid }) == true
    }
    print(passed && restored ? "PASS" : "FAIL", "menu, stream, bypass, bitrate and stereo handoff")
    return passed && restored
}
#endif
