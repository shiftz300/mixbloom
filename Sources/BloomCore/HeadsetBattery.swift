import Foundation

// Read the system's cached accessory report. No pairing, scanning or HFP session.
public struct HeadsetBattery: Equatable, Sendable {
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

// A macOS-owned output exposes PCM to HAL. Its wireless codec is available
// on some OS versions in the controller report produced by system_profiler.
// Accept a single active, named entry only. Never infer a codec from PCM.
public struct SystemCodec: Equatable, Sendable {
    public let name: String
    public let kbps: Int

    public static func parse(_ report: String, device: String) -> Self? {
        guard !device.isEmpty, device != "<private>" else { return nil }
        let pattern = #"AoS\s+1,\s*BtRt\s+(\d{1,4})\s+Kbps,\s*Codc\s+([\w .+-]{1,24}),[^\]}]*?DvNm\s+'(.*?)',\s*JtBf"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let source = report as NSString
        let matches = regex.matches(in: report, range: NSRange(location: 0, length: source.length))
            .filter { source.substring(with: $0.range(at: 3)) == device }
        guard matches.count == 1, let row = matches.first,
              let kbps = Int(source.substring(with: row.range(at: 1))), kbps > 0 else { return nil }
        let codec = source.substring(with: row.range(at: 2))
        guard codec.lowercased() != "unknown" else { return nil }
        return Self(name: codec, kbps: kbps)
    }

    // Called on the utility queue immediately after the accessory report.
    // Missing diagnostics or restricted access just leave the label empty.
    public static func read(device: String) -> Self? {
        let job = Process()
        job.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        job.arguments = ["show", "--last", "3s", "--style", "ndjson", "--predicate",
                         #"process == "bluetoothd" AND eventMessage CONTAINS "AuLQ" AND eventMessage CONTAINS "BtRt""#]
        let output = Pipe()
        job.standardOutput = output
        job.standardError = FileHandle.nullDevice
        do {
            try job.run()
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            job.waitUntilExit()
            guard job.terminationStatus == 0 else { return nil }
            for line in data.split(separator: 10).reversed() {
                if let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                   let report = event["eventMessage"] as? String, report.contains("AuLQ") {
                    return parse(report, device: device)
                }
            }
        } catch { return nil }
        return nil
    }
}
