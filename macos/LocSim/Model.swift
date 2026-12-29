// LocSim 应用的数据模型：设备列表、地图选点、收藏地点、当前定位会话。
// 所有设备操作都通过 App 内置的 locsim / go-ios 可执行文件完成，不需要外部服务。

import Foundation
import Combine
import CoreLocation
import AppKit


struct Favorite: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var lat: Double
    var lon: Double
}


/// 上一次成功下发过的虚拟定位坐标，用于下次打开 App 时恢复地图选点
struct LastLocation: Codable {
    var lat: Double
    var lon: Double
}

/// 线程安全的子进程句柄盒：用于在切换目标时中断正在跑的切换子进程
final class ProcessBox {
    private let lock = NSLock()
    private var process: Process?

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return process != nil
    }

    func setProcess(_ p: Process) {
        lock.lock()
        process = p
        lock.unlock()
    }

    func clearProcess(_ p: Process) {
        lock.lock()
        if process === p { process = nil }
        lock.unlock()
    }

    func cancelCurrent() {
        lock.lock()
        let p = process
        lock.unlock()
        guard let p = p, p.isRunning else { return }
        // 发 SIGINT 让 locsim 自己退出；1 秒后还没退再强杀
        kill(p.processIdentifier, SIGINT)
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) { [weak p] in
            if let p = p, p.isRunning {
                p.terminate()
            }
        }
    }
}

final class AppModel: ObservableObject {
    @Published var devices: [Device] = []
    /// 当前选中的手机（隧道只跟这台走）。只有用户在界面上点击选择时才会主动切隧道；
    /// 插拔设备导致的内部选中调整只更新状态显示，不会擅自动隧道。
    @Published var selectedUDID: String? = nil

    /// 用户在左侧列表点击选中某台手机：立即切换隧道并更新底部状态
    func selectDevice(udid: String) {
        guard udid != selectedUDID else { return }
        selectedUDID = udid
        tunnelUp = false
        session = nil
        switchTunnel(udid: udid)
    }
    @Published var pin: CLLocationCoordinate2D = CLLocationCoordinate2D(latitude: 34.3706, longitude: 108.8596)
    @Published var focusToken: Int = 0
    @Published var favorites: [Favorite] = []
    @Published var session: ActiveSession? = nil
    /// 当前选中的手机是否已有隧道（只代表选中这一台）
    @Published var tunnelUp: Bool = false
    @Published var message: String = ""
    @Published var busy: Bool = false
    @Published var refreshing: Bool = false

    private let queue = DispatchQueue(label: "locsim.refresh")
    // 定位/恢复操作单独排队，不跟刷新抢同一个串行队列
    private let opQueue = DispatchQueue(label: "locsim.op")
    private var gate = RefreshGate()

    /// 设备详情缓存：启动时先按缓存显示设备列表，不必等 go-ios info 拉完
    private func loadDeviceCache() {
        guard let data = try? Data(contentsOf: supportDir.appendingPathComponent("devices_cache.json")),
              let cached = try? JSONDecoder().decode([Device].self, from: data) else { return }
        devices = cached
    }

    private func saveDeviceCache(_ list: [Device]) {
        let enc = JSONEncoder()
        if let data = try? enc.encode(list) {
            try? data.write(to: supportDir.appendingPathComponent("devices_cache.json"), options: .atomic)
        }
    }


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
        loadDeviceCache()
        // 不设定时器：平时不自动刷新；只在启动、手动刷新、点击选择手机、定位/恢复完成、以及 USB 插拔事件时刷新
        refreshDevices()
        startUSBWatcher()
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.shutdown()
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
        runCancellable(args, pidBox: nil)
    }

    /// 带取消能力的子进程调用：取消时 SIGINT 中断 locsim，让它停止等待隧道，不必等满 20 秒超时
    @discardableResult
    private func runCancellable(_ args: [String], pidBox: ProcessBox?) -> (code: Int32, output: String) {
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
        pidBox?.setProcess(p)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        pidBox?.clearProcess(p)
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    // MARK: - 按需刷新（不设定时器，避免转圈频繁、抢占操作队列）

    /// 监听 usbmuxd 设备推送：数据线（USB）和 Wi-Fi 网络连接的手机上线/下线时都会推送，平时不轮询
    private var muxWatcher: UsbMuxWatcher?
    private var muxRefreshDebounce: Timer?

    private func startUSBWatcher() {
        let w = UsbMuxWatcher { [weak self] _, _ in
            self?.scheduleMuxRefresh()
        }
        w.start()
        muxWatcher = w
    }

    private func scheduleMuxRefresh() {
        // 合并 0.5 秒内连续的事件（一台手机接入时 usbmuxd 可能连发多条），最多 0.5 秒后就发起刷新
        muxRefreshDebounce?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            self?.refreshDevices()
            // 网络连接的手机握手稍慢，3 秒后再补一次轻量核对（若列表还没变则不再重拉详情）
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.refreshStatus()
            }
        }
        muxRefreshDebounce = t
    }

    /// 完整刷新：拉取设备详情（名称/型号/系统版本，要调 go-ios info，比较慢），并拉隧道状态。
    /// 只在启动、用户点“刷新”按钮、或 USB 插拔触发时调用。
    func refreshDevices() {
        guard let token = gate.begin() else { return }
        refreshing = true
        queue.async { [weak self] in
            guard let self = self else { return }
            let devRes = self.run(["devices"])
            let devs = AppModel.parseDevices(devRes.output)
            let statOut = self.run(["status"]).output
            let st = StatusParser.parseStatus(statOut)
            DispatchQueue.main.async {
                let outcome = self.gate.finish(token)
                self.refreshing = false
                if outcome == .apply {
                    // 命令执行失败（例如超时）时不覆盖现有列表，避免误显示“未检测到已连接的手机”
                    let queryFailed = devRes.code != 0
                    if !queryFailed {
                        // 合并时保留已知设备详情：本次 go-ios info 超时（返回 ?）时沿用上次的名字，不闪成 ?
                        let merged = AppModel.mergeDevices(devs, old: self.devices)
                        if self.devices != merged {
                            self.devices = merged
                            self.saveDeviceCache(merged)
                        }
                    }
                    self.applyStatus(tunnelUdids: st.tunnelUdids, session: st.session)
                    // 选中项的修正只更新选中状态（不触发隧道切换），防止插拔把隧道切到别的手机
                    if let sel = self.selectedUDID, self.devices.contains(where: { $0.udid == sel }) {
                        // 保持当前选择
                    } else {
                        self.selectedUDID = self.devices.first?.udid
                        self.tunnelUp = self.selectedUDID.map { st.tunnelUdids.contains($0) } ?? false
                    }
                    if queryFailed {
                        self.message = "查询手机列表失败（可能是连接不稳定），请重新插拔数据线或点刷新"
                    }
                }
                if self.gate.takePending() {
                    self.refreshDevices()
                }
            }
        }
    }

    /// 轻量刷新：只查隧道和当前定位（locsim status，不调 go-ios info，零点几秒返回）。
    /// 定位/恢复完成后、切换隧道完成后调用；若期间设备插拔了则自动升级为完整刷新。
    private var statusGate = RefreshGate()

    func refreshStatus() {
        guard let token = statusGate.begin() else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            let statOut = self.run(["status"]).output
            let st = StatusParser.parseStatus(statOut)
            DispatchQueue.main.async {
                let outcome = self.statusGate.finish(token)
                if outcome == .apply {
                    self.applyStatus(tunnelUdids: st.tunnelUdids, session: st.session)
                    // 设备插拔变化时才拉设备详情；点切换隧道等普通状态变化只走轻量刷新
                    let known = Set(self.devices.map { $0.udid })
                    if !st.udids.isEmpty && Set(st.udids) != known {
                        self.refreshDevices()
                    }
                }
                if self.statusGate.takePending() {
                    self.refreshStatus()
                }
            }
        }
    }

    private func applyStatus(tunnelUdids: Set<String>, session: ActiveSession?) {
        guard tunnelTargetUDID == nil else { return } // 切隧道期间由切隧道任务自己更新状态
        if let sel = selectedUDID {
            tunnelUp = tunnelUdids.contains(sel)
        }
        self.session = session
    }

    /// 隧道切换状态：记录正在切到哪台手机，连点切换时以最后一次选择为准。
    /// 下面 3 个状态只在主线程读写；后台队列通过 main.sync 读取代次判断是否过期。
    private(set) var tunnelTargetUDID: String?
    private var tunnelGeneration = 0
    private let tunnelPidBox = ProcessBox()
    private let tunnelSwitchQueue = DispatchQueue(label: "locsim.tunnel.switch")

    private var tunnelSwitching: Bool { tunnelTargetUDID != nil }

    /// 把隧道切到指定手机（locsim tunnel 会先停掉其它手机的定位会话和隧道，再启动这台的隧道）。
    /// 如果上一次切换还没结束：取消它（中断旧子进程）并立即切到新的目标，不等旧切换超时。
    private func switchTunnel(udid: String) {
        if let currentTarget = tunnelTargetUDID, currentTarget == udid {
            return // 已经在切到同一台手机，不重复发起
        }
        tunnelGeneration &+= 1
        let gen = tunnelGeneration
        tunnelTargetUDID = udid
        tunnelUp = false
        busy = true
        message = "正在切换隧道到 \(deviceName(udid))…"
        statusGate.invalidate() // 丢弃切换前发出的轻量状态结果（不动设备列表刷新）

        // 先取消上一次仍在运行的切换子进程，让它立即退出并释放隧道资源
        tunnelPidBox.cancelCurrent()

        tunnelSwitchQueue.async { [weak self] in
            guard let self = self else { return }
            // 等被取消的旧子进程退出（最多等 3 秒，不无限等），避免新旧切换同时抢隧道
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline && self.tunnelPidBox.isRunning {
                usleep(30_000)
            }
            // 期间若用户又切了别的手机，本次任务直接作废，不执行旧命令
            guard self.isGenerationCurrent(gen) else { return }
            let r = self.runCancellable(["tunnel", "--udid", udid], pidBox: self.tunnelPidBox)
            DispatchQueue.main.async {
                // 只处理“仍然是当前这一次”的结果，过期切换不覆盖状态、不报错
                guard self.isGenerationCurrent(gen) else { return }
                self.tunnelTargetUDID = nil
                self.busy = false
                self.statusGate.invalidate()
                if r.code == 0 {
                    self.tunnelUp = true
                    self.message = "隧道已就绪：\(self.deviceName(udid))"
                } else {
                    self.tunnelUp = false
                    self.message = "隧道切换失败：" + r.output.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                self.refreshStatus()
            }
        }
    }

    private func isGenerationCurrent(_ gen: Int) -> Bool {
        if Thread.isMainThread {
            return tunnelGeneration == gen
        }
        return DispatchQueue.main.sync { self.tunnelGeneration == gen }
    }

    static func parseDevices(_ out: String) -> [Device] { StatusParser.parseDevices(out) }
    static func mergeDevices(_ newList: [Device], old oldList: [Device]) -> [Device] { StatusParser.mergeDevices(newList, old: oldList) }

    // MARK: - 定位操作

    func locateAtPin() {
        setLocation(lat: pin.latitude, lon: pin.longitude)
    }

    /// 以地图坐标（大陆为 GCJ-02，大陆以外为 WGS-84）下发定位。
    /// 坐标换算统一由 locsim CLI 完成（大陆内自动 GCJ-02 → WGS-84），App 直接传地图坐标。
    func setLocation(lat: Double, lon: Double) {
        guard let udid = selectedUDID else {
            message = "请先连接并选择一台手机"
            return
        }
        if tunnelSwitching {
            message = "正在切换隧道，请稍候…"
            return
        }
        busy = true
        message = "正在下发定位…"
        let latS = String(format: "%.6f", lat)
        let lonS = String(format: "%.6f", lon)
        opQueue.async { [weak self] in
            guard let self = self else { return }
            let r = self.run(["set", latS, lonS, "--udid", udid, "--detach"])
            DispatchQueue.main.async {
                self.busy = false
                self.gate.invalidate()
                if r.code == 0 {
                    self.message = "已定位：\(latS), \(lonS)"
                    self.session = ActiveSession(udid: udid, lat: Double(latS) ?? lat, lon: Double(lonS) ?? lon)
                    self.tunnelUp = true
                    // 记录本次定位位置（地图坐标），下次打开 App 时选点和地图都从这里开始
                    self.saveLastLocation(lat: Double(latS) ?? lat, lon: Double(lonS) ?? lon)
                } else {
                    self.message = "定位失败：" + r.output.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                self.refreshStatus()
            }
        }
    }

    func clearLocation() {
        guard let udid = selectedUDID, !tunnelSwitching else { return }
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
                self.refreshStatus()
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
