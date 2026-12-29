// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MixBloom",
    platforms: [.macOS("14.2")],
    targets: [
        .target(name: "GainRT", linkerSettings: [.linkedFramework("CoreAudio")]),
        .target(name: "BloomCore", dependencies: ["GainRT"]),
        .executableTarget(name: "MixBloom", dependencies: ["BloomCore"]),
        .executableTarget(name: "Checks", dependencies: ["BloomCore", "GainRT"], path: "Tests/Checks")
    ],
    cLanguageStandard: .c11
)
