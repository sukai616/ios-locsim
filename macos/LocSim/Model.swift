// LocSim 应用的数据模型：设备列表、地图选点、收藏地点、当前定位会话。
// 所有设备操作都通过 App 内置的 locsim / go-ios 可执行文件完成，不需要外部服务。

import Foundation
import Combine
import CoreLocation
import AppKit

struct Device: Identifiable, Equatable {
    let udid: String
    let name: String
    let model: String
    let version: String
    var id: String { udid }
}

struct Favorite: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var lat: Double
    var lon: Double
}

struct ActiveSession: Equatable {
    var udid: String
    var lat: Double
    var lon: Double
}

/// 上一次成功下发过的虚拟定位坐标，用于下次打开 App 时恢复地图选点
struct LastLocation: Codable {
    var lat: Double
    var lon: Double
}

final class AppModel: ObservableObject {
    @Published var devices: [Device] = []
    @Published var selectedUDID: String? = nil
    @Published var pin: CLLocationCoordinate2D = CLLocationCoordinate2D(latitude: 34.3706, longitude: 108.8596)
    @Published var focusToken: Int = 0
    @Published var favorites: [Favorite] = []
    @Published var session: ActiveSession? = nil
    @Published var tunnelUp: Bool = false
    @Published var message: String = ""
    @Published var busy: Bool = false
    @Published var refreshing: Bool = false

    private let queue = DispatchQueue(label: "locsim.refresh")
    // 定位/恢复操作单独排队，不跟定时刷新抢同一个串行队列，避免点击后还要等刷新跑完
    private let opQueue = DispatchQueue(label: "locsim.op")
    private var gate = RefreshGate()
    private var timer: Timer?
    private let cliURL: URL
    private let goIosURL: URL
    private let supportDir: URL

    init() {
        let res = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        cliURL = res.appendingPathComponent("locsim")
        goIosURL = res.appendingPathComponent("go-ios")
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocSim", isDirectory: true)
        supportDir = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        loadFavorites()
        loadLastLocation()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.shutdown()
        }
        // 切回 App 时立即刷新一次，不用等下一个定时周期
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
    }

    var selectedDevice: Device? {
        devices.first { $0.udid == selectedUDID }
    }

    func deviceName(_ udid: String) -> String {
        devices.first { $0.udid == udid }?.name ?? udid
    }

    // MARK: - 调用 locsim CLI

    @discardableResult
    private func run(_ args: [String]) -> (code: Int32, output: String) {
        let p = Process()
        p.executableURL = cliURL
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["GO_IOS_BIN"] = goIosURL.path
        p.environment = env
        p.currentDirectoryURL = supportDir
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
        } catch {
            return (-1, "无法启动 \(cliURL.path)：\(error.localizedDescription)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    // MARK: - 定时刷新设备与状态

    /// 刷新已连接手机列表和当前定位状态；同一时间只跑一次
    func refresh() {
        guard let token = gate.begin() else { return }
        refreshing = true
        queue.async { [weak self] in
            guard let self = self else { return }
            let devOut = self.run(["devices"]).output
            let devs = AppModel.parseDevices(devOut)
            let statOut = self.run(["status"]).output
            let (tunnel, sess) = AppModel.parseStatus(statOut)
            DispatchQueue.main.async {
                // 刷新期间若已完成定位/恢复操作，这份结果已过期，丢弃后重新刷新
                let outcome = self.gate.finish(token)
                self.refreshing = false
                if outcome == .apply {
                    if self.devices != devs { self.devices = devs }
                    if let sel = self.selectedUDID, devs.contains(where: { $0.udid == sel }) {
                        // 保持当前选择
                    } else {
                        self.selectedUDID = devs.first?.udid
                    }
                    self.tunnelUp = tunnel
                    self.session = sess
                }
                if self.gate.takePending() {
                    self.refresh()
                }
            }
        }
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

    static func parseStatus(_ out: String) -> (Bool, ActiveSession?) {
        var tunnel = false
        var sess: ActiveSession? = nil
        for line in out.split(separator: "\n") {
            let s = String(line)
            if s.contains("隧道运行中") { tunnel = true }
            // 状态以 locsim 记录的手机实际模拟位置为准（“定位中: <udid> <lat> <lon>”）。
            // 这里记录的是设备坐标（WGS-84），统一换算成地图坐标（GCJ-02）后供界面显示和地图选点使用
            if s.hasPrefix("定位中: ") {
                let parts = s.dropFirst(5).split(separator: " ").map(String.init)
                if parts.count >= 3, let lat = Double(parts[1]), let lon = Double(parts[2]) {
                    let m = mapCoordinate(lat: lat, lon: lon)
                    sess = ActiveSession(udid: parts[0], lat: m.lat, lon: m.lon)
                }
            }
        }
        return (tunnel, sess)
    }

    // MARK: - 定位操作

    func locateAtPin() {
        setLocation(lat: pin.latitude, lon: pin.longitude)
    }

    /// 以地图坐标（大陆为 GCJ-02，大陆以外为 WGS-84）下发定位。
    /// 大陆内需要先换算成设备使用的 WGS-84，否则手机上会偏移约 300~600 米。
    func setLocation(lat: Double, lon: Double) {
        guard let udid = selectedUDID else {
            message = "请先连接并选择一台手机"
            return
        }
        busy = true
        message = "正在下发定位…"
        // 换算成设备坐标（WGS-84）后再交给 locsim
        let device = CoordinateTransform.gcj02ToWgs84(lat: lat, lon: lon)
        let latS = String(format: "%.6f", device.lat)
        let lonS = String(format: "%.6f", device.lon)
        opQueue.async { [weak self] in
            guard let self = self else { return }
            let r = self.run(["set", latS, lonS, "--udid", udid, "--detach"])
            DispatchQueue.main.async {
                self.busy = false
                self.gate.invalidate()
                if r.code == 0 {
                    // 消息里显示的是用户选中的地图坐标；状态里保存设备实际坐标，界面上再换算回地图坐标显示
                    self.message = String(format: "已定位：%.6f, %.6f", lat, lon)
                    self.session = ActiveSession(udid: udid, lat: Double(latS) ?? device.lat, lon: Double(lonS) ?? device.lon)
                    self.tunnelUp = true
                    // 记录本次定位位置（地图坐标），下次打开 App 时选点和地图都从这里开始
                    self.saveLastLocation(lat: lat, lon: lon)
                } else {
                    self.message = "定位失败：" + r.output.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                self.refresh()
            }
        }
    }

    /// 设备实际模拟坐标（WGS-84）对应的地图坐标，用于界面显示
    static func mapCoordinate(lat: Double, lon: Double) -> (lat: Double, lon: Double) {
        CoordinateTransform.wgs84ToGcj02(lat: lat, lon: lon)
    }

    /// 地图坐标（GCJ-02）对应的设备坐标（WGS-84）
    static func deviceCoordinate(lat: Double, lon: Double) -> (lat: Double, lon: Double) {
        CoordinateTransform.gcj02ToWgs84(lat: lat, lon: lon)
    }

    func clearLocation() {
        guard let udid = selectedUDID else { return }
        busy = true
        message = "正在恢复真实位置…"
        opQueue.async { [weak self] in
            guard let self = self else { return }
            let r = self.run(["clear", "--udid", udid])
            DispatchQueue.main.async {
                self.busy = false
                self.gate.invalidate()
                self.message = r.code == 0
                    ? "已恢复真实位置"
                    : "恢复失败：" + r.output.trimmingCharacters(in: .whitespacesAndNewlines)
                self.refresh()
            }
        }
    }

    /// 退出 App 时结束定位会话和隧道，让手机回到真实位置
    func shutdown() {
        opQueue.sync {
            _ = self.run(["stop"])
        }
    }

    // MARK: - 上次定位位置

    private var lastLocationURL: URL {
        supportDir.appendingPathComponent("last_location.json")
    }

    private func loadLastLocation() {
        guard let data = try? Data(contentsOf: lastLocationURL),
              let saved = try? JSONDecoder().decode(LastLocation.self, from: data) else { return }
        // last_location.json 保存的是地图坐标（GCJ-02），可直接用于地图选点
        pin = CLLocationCoordinate2D(latitude: saved.lat, longitude: saved.lon)
    }

    private func saveLastLocation(lat: Double, lon: Double) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(LastLocation(lat: lat, lon: lon)) {
            try? data.write(to: lastLocationURL, options: .atomic)
        }
    }

    // MARK: - 收藏地点

    private var favoritesURL: URL {
        supportDir.appendingPathComponent("favorites.json")
    }

    private func loadFavorites() {
        if let data = try? Data(contentsOf: favoritesURL),
           let list = try? JSONDecoder().decode([Favorite].self, from: data) {
            favorites = list
        } else {
            favorites = [Favorite(name: "西安交通大学城市学院南门", lat: 34.3706, lon: 108.8596)]
            saveFavorites()
        }
    }

    private func saveFavorites() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(favorites) {
            try? data.write(to: favoritesURL, options: .atomic)
        }
    }

    func defaultFavoriteName() -> String {
        let n = favorites.count + 1
        return "地点 \(n)"
    }

    func addFavorite(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let final = trimmed.isEmpty ? "未命名地点" : trimmed
        favorites.append(Favorite(name: final, lat: pin.latitude, lon: pin.longitude))
        saveFavorites()
        message = "已收藏：\(final)"
    }

    func removeFavorite(_ fav: Favorite) {
        favorites.removeAll { $0.id == fav.id }
        saveFavorites()
    }

    /// 一键收藏定位：移动地图选点到收藏位置并立即下发
    func applyFavorite(_ fav: Favorite) {
        pin = CLLocationCoordinate2D(latitude: fav.lat, longitude: fav.lon)
        focusToken += 1
        setLocation(lat: fav.lat, lon: fav.lon)
    }
}
