import Foundation

// Read the system's cached accessory report. No pairing, scanning or HFP session.
public struct HeadsetBattery: Sendable {
    private let name: String
    private let address: String?
    public let percent: Int
    public let detail: String

    private static func address(_ value: String?) -> String? {
        guard let value, value.utf8.count >= 17 else { return nil }
        let parts = value.prefix(17).split(whereSeparator: { $0 == ":" || $0 == "-" })
        guard parts.count == 6, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isHexDigit) }) else { return nil }
        return parts.joined().uppercased()
    }

    public static func match(_ entries: [Self], uid: String, name: String) -> Self? {
        let id = address(uid)
        let matches = entries.filter { id != nil ? $0.address == id : $0.name == name }
        return matches.count == 1 ? matches[0] : nil
    }

    public static func parse(_ data: Data) -> [Self] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let adapters = root["SPBluetoothDataType"] as? [[String: Any]] else { return [] }
        var result: [Self] = []
        for adapter in adapters {
            guard let devices = adapter["device_connected"] as? [[String: [String: Any]]] else { continue }
            for item in devices {
                for (name, fields) in item {
                    func level(_ suffix: String) -> Int? {
                        guard let raw = fields["device_batteryLevel" + suffix] else { return nil }
                        let text = String(describing: raw).trimmingCharacters(in: .whitespaces)
                        guard let n = Int(text.hasSuffix("%") ? String(text.dropLast()) : text),
                              (0...100).contains(n) else { return nil }
                        return n
                    }
                    let left = level("Left"), right = level("Right")
                    guard let n = level("Main") ?? [left, right].compactMap({ $0 }).min() else { continue }
                    let parts = [left.map { "左 \($0)%" }, right.map { "右 \($0)%" },
                                 level("Case").map { "充电盒 \($0)%" }].compactMap { $0 }
                    result.append(Self(name: name, address: address(fields["device_address"] as? String),
                                       percent: n, detail: parts.isEmpty ? "电量 \(n)%" : parts.joined(separator: " · ")))
                }
            }
        }
        return result
    }

    public static func read() -> [Self] {
        let job = Process()
        job.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        job.arguments = ["SPBluetoothDataType", "-json", "-timeout", "4"]
        let output = Pipe()
        job.standardOutput = output
        job.standardError = FileHandle.nullDevice
        do {
            try job.run()
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            job.waitUntilExit()
            return job.terminationStatus == 0 ? parse(data) : []
        } catch { return [] }
    }
}
