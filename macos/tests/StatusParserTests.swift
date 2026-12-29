// StatusParser 的单元测试：解析隧道状态、设备列表、定位坐标以及 ? 详情回退合并。

import Foundation

// 只包含纯数据类型，避免把 AppModel 的 SwiftUI/Combine 依赖带进测试二进制
@main
struct StatusParserTests {
    static var failures = 0

    static func expect(_ cond: Bool, _ name: String) {
        if cond { print("✓ \(name)") } else { failures += 1; print("✗ \(name)") }
    }

    static func main() {
        let out = """
        隧道运行中，已建立隧道的设备: 00008020-AAA
        设备: 00008020-AAA, 00008120-BBB
        定位中: 00008020-AAA 34.367121 108.858425
        """
        let p = StatusParser.parseStatus(out)
        expect(p.tunnelUdids == ["00008020-AAA"], "隧道 UDID 解析正确")
        expect(p.udids == ["00008020-AAA", "00008120-BBB"], "设备 UDID 列表解析正确")
        expect(p.session?.udid == "00008020-AAA" && abs((p.session?.lat ?? 0) - 34.367121) < 1e-9, "定位坐标解析正确")

        let empty = StatusParser.parseStatus("隧道未运行\n设备: U1\n")
        expect(empty.tunnelUdids.isEmpty && empty.session == nil && empty.udids == ["U1"], "隧道未运行时解析正确")

        // 复现原问题：go-ios info 超时返回 ?，设备列表把 sukPhone 覆盖成 ? 和 iOS ?
        let old = [
            Device(udid: "A", name: "sukPhone", model: "iPhone11,2", version: "18.7.12"),
        ]
        let fresh = [
            Device(udid: "A", name: "?", model: "?", version: "?"),
        ]
        let merged = StatusParser.mergeDevices(fresh, old: old)
        expect(merged.first?.name == "sukPhone" && merged.first?.version == "18.7.12", "info 超时 ? 时沿用旧设备名称而不是显示 ?")

        let devOut = "UDID                       名称               型号               系统版本\nA  sukPhone  iPhone11,2  18.7.12\n"
        expect(StatusParser.parseDevices(devOut) == old, "parseDevices 正常解析")

        if failures > 0 { print("\(failures) 项失败"); exit(1) }
        print("全部通过")
    }
}
