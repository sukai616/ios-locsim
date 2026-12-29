// 主界面：左侧设备列表 + 收藏地点，右侧地图选点和定位控制栏。

import SwiftUI
import MapKit

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showAddFavorite = false
    @State private var newFavoriteName = ""

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 300)
                .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            VStack(spacing: 0) {
                ZStack(alignment: .topTrailing) {
                    MapView(pin: $model.pin, focusToken: model.focusToken)
                    Text("点击地图选择位置")
                        .font(.caption)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(12)
                }
                Divider()
                controlBar
            }
        }
        .frame(minWidth: 980, minHeight: 640)
        .sheet(isPresented: $showAddFavorite) { addFavoriteSheet }
    }

    // MARK: - 左侧栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "mappin.and.ellipse")
                    .font(.title2)
                    .foregroundStyle(.tint)
                Text("LocSim")
                    .font(.title2.bold())
                Spacer()
                Text("iOS 虚拟定位")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 14)

            HStack(spacing: 4) {
                sectionTitle("已连接的手机", icon: "iphone")
                Spacer()
                if model.refreshing {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.trailing, 14)
                        .padding(.bottom, 8)
                } else {
                    Button {
                        model.refreshDevices()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("手动刷新手机列表和定位状态（平时不自动定时刷新）")
                    .padding(.trailing, 14)
                    .padding(.bottom, 8)
                }
            }
            if model.devices.isEmpty {
                hint("未检测到已连接的 iPhone\n请用数据线连接，并在手机上点“信任”")
            } else {
                VStack(spacing: 6) {
                    ForEach(model.devices) { device in
                        deviceRow(device)
                    }
                }
                .padding(.horizontal, 10)
            }

            Divider().padding(.vertical, 14).padding(.horizontal, 12)

            HStack {
                sectionTitle("收藏地点", icon: "star.fill")
                Spacer()
                Button {
                    newFavoriteName = model.defaultFavoriteName()
                    showAddFavorite = true
                } label: {
                    Label("收藏当前点", systemImage: "plus")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .padding(.trailing, 14)
            }
            if model.favorites.isEmpty {
                hint("还没有收藏地点\n在地图上选好位置后点“收藏当前点”")
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(model.favorites) { fav in
                            favoriteRow(fav)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func sectionTitle(_ title: String, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundColor(.secondary)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.vertical, 18)
    }

    private func deviceRow(_ device: Device) -> some View {
        let selected = device.udid == model.selectedUDID
        let simulating = model.session?.udid == device.udid
        return Button {
            model.selectDevice(udid: device.udid)
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(simulating ? Color.green : Color.green.opacity(0.35))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(device.name)
                            .font(.body.weight(.medium))
                            .foregroundColor(.primary)
                        if simulating {
                            Text("定位中")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(.green)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.green.opacity(0.15)))
                        }
                    }
                    Text("\(device.model) · iOS \(device.version)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if let s = model.session, simulating {
                        // 显示地图坐标（与地图上的选点一致）
                        Text(String(format: "模拟位置 %.4f, %.4f", s.lat, s.lon))
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? Color.accentColor.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("UDID: \(device.udid)")
    }

    private func favoriteRow(_ fav: Favorite) -> some View {
        Button {
            model.applyFavorite(fav)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "mappin.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(fav.name)
                        .font(.body)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(String(format: "%.4f, %.4f", fav.lat, fav.lon))
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                }
                Spacer()
                Image(systemName: "location.fill")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("点击直接定位到该地点")
        .contextMenu {
            Button("删除收藏", role: .destructive) {
                model.removeFavorite(fav)
            }
        }
    }

    // MARK: - 底部控制栏

    private var controlBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("地图选点坐标")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(String(format: "%.6f, %.6f", model.pin.latitude, model.pin.longitude))
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                    if CoordinateTransform.isOutOfChina(lat: model.pin.latitude, lon: model.pin.longitude) {
                        Text("中国大陆以外，按 WGS-84 直接下发")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    } else {
                        Text("大陆地图坐标为 GCJ-02，locsim 下发时自动换算为设备坐标 WGS-84")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                Button {
                    model.locateAtPin()
                } label: {
                    Label("定位到此", systemImage: "location.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.selectedUDID == nil || model.busy)

                Button {
                    model.clearLocation()
                } label: {
                    Label("恢复真实位置", systemImage: "location.slash")
                }
                .controlSize(.large)
                .disabled(model.selectedUDID == nil || model.busy)
            }

            HStack(spacing: 8) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                Text(statusText)
                    .font(.callout)
                    .lineLimit(1)
                Spacer()
                if !model.message.isEmpty {
                    Text(model.message)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// 当前选中的手机是否正在使用模拟定位
    private var selectedIsSimulating: Bool {
        guard let s = model.session, let sel = model.selectedUDID else { return false }
        return s.udid == sel
    }

    private var statusDotColor: Color {
        if model.tunnelTargetUDID != nil { return Color.orange }
        return selectedIsSimulating ? Color.green : Color.secondary.opacity(0.5)
    }

    /// 状态栏文案：以当前选中的手机为主，正在切隧道时立即显示切换中
    private var statusText: String {
        if let target = model.tunnelTargetUDID {
            return "正在切换隧道到 \(model.deviceName(target))…"
        }
        if let s = model.session {
            let name = model.deviceName(s.udid)
            if s.udid == model.selectedUDID {
                return String(format: "定位中：%@ → %.4f, %.4f", name, s.lat, s.lon)
            }
            return String(format: "当前手机未定位（真实位置）；%@ 正在定位中 → %.4f, %.4f", name, s.lat, s.lon)
        }
        if model.tunnelUp {
            return "未定位（手机处于真实位置），\(model.selectedDevice?.name ?? "当前手机")隧道已就绪"
        }
        if let sel = model.selectedDevice {
            return "隧道未就绪（\(sel.name)），点击「定位到此」会自动重试连接"
        }
        return "未定位（手机处于真实位置）"
    }

    // MARK: - 收藏弹窗

    private var addFavoriteSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("收藏当前地点")
                .font(.headline)
            Text(String(format: "地图选点坐标：%.6f, %.6f", model.pin.latitude, model.pin.longitude))
                .font(.caption)
                .foregroundColor(.secondary)
            Text("保存的是地图坐标（GCJ-02），locsim 下发时会自动换算为设备坐标")
                .font(.caption2)
                .foregroundColor(.secondary)
            TextField("地点名称", text: $newFavoriteName)
                .textFieldStyle(.roundedBorder)
                .frame(width: 340)
                .onSubmit { saveFavorite() }
            HStack {
                Spacer()
                Button("取消") { showAddFavorite = false }
                    .keyboardShortcut(.cancelAction)
                Button("保存") { saveFavorite() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 400)
    }

    private func saveFavorite() {
        model.addFavorite(name: newFavoriteName)
        showAddFavorite = false
    }
}
