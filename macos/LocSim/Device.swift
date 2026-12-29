// 设备与定位会话的纯数据类型（供 AppModel 与单元测试共用）

import Foundation

struct Device: Identifiable, Equatable, Codable {
    let udid: String
    let name: String
    let model: String
    let version: String
    var id: String { udid }
}

struct ActiveSession: Equatable {
    var udid: String
    var lat: Double
    var lon: Double
}
