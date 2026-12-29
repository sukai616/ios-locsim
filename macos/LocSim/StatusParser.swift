// 解析 locsim CLI 输出的纯逻辑：设备列表、隧道与定位状态，以及设备详情的缓存合并。
// 单独放在不依赖 AppKit/SwiftUI 的文件里，方便单元测试。

import Foundation

struct ParsedStatus {
    var tunnelUdids: Set<String>
    var session: ActiveSession?
    var udids: [String]
}

enum StatusParser {
    static func parseStatus(_ out: String) -> ParsedStatus {
        var tunnelUdids: Set<String> = []
        var sess: ActiveSession? = nil
        var udids: [String] = []
        for line in out.split(separator: "\n") {
            let s = String(line)
            // “隧道运行中，已建立隧道的设备: udid1, udid2”
            if let range = s.range(of: "已建立隧道的设备: ") {
                let list = String(s[range.upperBound...])
                for u in list.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !u.isEmpty {
                    tunnelUdids.insert(u)
                }
            }
            // “设备: udid1, udid2”（来自 locsim status 的轻量设备列表）
            if s.hasPrefix("设备: "), let range = s.range(of: "设备: ") {
                let list = String(s[range.upperBound...])
                udids = list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            // “定位中: <udid> <lat> <lon>”（locsim 输出的已是地图坐标 GCJ-02）
            if s.hasPrefix("定位中: ") {
                let parts = s.dropFirst(5).split(separator: " ").map(String.init)
                if parts.count >= 3, let lat = Double(parts[1]), let lon = Double(parts[2]) {
                    sess = ActiveSession(udid: parts[0], lat: lat, lon: lon)
                }
            }
        }
        return ParsedStatus(tunnelUdids: tunnelUdids, session: sess, udids: udids)
    }

    static func parseDevices(_ out: String) -> [Device] {
        var result: [Device] = []
        for line in out.split(separator: "\n").dropFirst() {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 4 else { continue }
            let udid = parts[0]
            let version = parts[parts.count - 1]
            let model = parts[parts.count - 2]
            let name = parts[1..<(parts.count - 2)].joined(separator: " ")
            result.append(Device(udid: udid, name: name, model: model, version: version))
        }
        return result
    }

    /// 新拉到的设备若详情是占位符“?”（go-ios info 超时/失败），沿用旧缓存里的详情，避免界面闪成 ?
    static func mergeDevices(_ newList: [Device], old oldList: [Device]) -> [Device] {
        newList.map { d in
            if d.name == "?" || d.name.isEmpty, let old = oldList.first(where: { $0.udid == d.udid }) {
                return old
            }
            return d
        }
    }
}
