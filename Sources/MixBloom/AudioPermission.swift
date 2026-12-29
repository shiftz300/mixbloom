import CoreAudio
import Foundation

// Core Audio requests system audio access at device start. Include no processes,
// attach no hardware output and never read buffers or change a playback route.
func requestAudioPermission() -> OSStatus {
    let desc = CATapDescription(stereoMixdownOfProcesses: [])
    desc.name = "MixBloom"
    desc.isPrivate = true
    desc.muteBehavior = .unmuted
    var tap = AudioObjectID(0)
    var status = AudioHardwareCreateProcessTap(desc, &tap)
    guard status == noErr else { return status }
    defer { AudioHardwareDestroyProcessTap(tap) }

    let config: [String: Any] = [
        kAudioAggregateDeviceNameKey: "MixBloom",
        kAudioAggregateDeviceUIDKey: "org.mixbloom.permission." + UUID().uuidString,
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceTapAutoStartKey: true,
        kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString]]
    ]
    var device = AudioObjectID(0)
    status = AudioHardwareCreateAggregateDevice(config as CFDictionary, &device)
    guard status == noErr else { return status }
    defer { AudioHardwareDestroyAggregateDevice(device) }

    var proc: AudioDeviceIOProcID?
    status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, _, _, _, _ in }
    guard status == noErr, let proc else { return status }
    defer { AudioDeviceDestroyIOProcID(device, proc) }
    status = AudioDeviceStart(device, proc)
    if status == noErr { AudioDeviceStop(device, proc) }
    return status
}
