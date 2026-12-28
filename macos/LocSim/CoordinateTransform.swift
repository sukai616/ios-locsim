// 中国大陆地图坐标转换：GCJ-02（国测局/高德/苹果地图中国区）与 WGS-84（GPS/设备定位）互转。
//
// 背景：苹果地图在中国大陆使用 GCJ-02 坐标系的瓦片，MKMapView 点击得到的坐标也是 GCJ-02；
// 而 iPhone 的定位服务（go-ios 下发的坐标）使用 WGS-84。直接把地图选点下发给设备，
// 手机上的定位会偏移约 300~600 米。
// 现在坐标换算统一由 locsim CLI 完成（set 默认接收地图坐标、status 输出地图坐标），
// 界面只在选点说明里用到 isOutOfChina；这里保留完整转换，供需要时在 App 内使用。

import Foundation

enum CoordinateTransform {
    // 克拉索夫斯基椭球参数（GCJ-02 算法固定常量）
    private static let a = 6378245.0
    private static let ee = 0.00669342162296594323

    /// 是否在中国大陆范围之外（范围外不做偏移，返回原坐标）
    static func isOutOfChina(lat: Double, lon: Double) -> Bool {
        lon < 72.004 || lon > 137.8347 || lat < 0.8293 || lat > 55.8271
    }

    private static func transformLat(_ x: Double, _ y: Double) -> Double {
        var r = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        r += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        r += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        r += (160.0 * sin(y / 12.0 * .pi) + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return r
    }

    private static func transformLon(_ x: Double, _ y: Double) -> Double {
        var r = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        r += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        r += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        r += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return r
    }

    /// WGS-84 → GCJ-02（设备定位坐标 → 大陆地图上显示的位置）
    static func wgs84ToGcj02(lat: Double, lon: Double) -> (lat: Double, lon: Double) {
        if isOutOfChina(lat: lat, lon: lon) {
            return (lat, lon)
        }
        var dLat = transformLat(lon - 105.0, lat - 35.0)
        var dLon = transformLon(lon - 105.0, lat - 35.0)
        let radLat = lat / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1 - ee)) / (magic * sqrtMagic) * .pi)
        dLon = (dLon * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return (lat + dLat, lon + dLon)
    }

    /// GCJ-02 → WGS-84（大陆地图选点 → 下发给设备的真实坐标）
    /// 没有精确的解析逆变换，这里用迭代法逼近：反复用正向变换修正差值，直到误差小于 1e-12 度（约 0.1 毫米）
    static func gcj02ToWgs84(lat: Double, lon: Double) -> (lat: Double, lon: Double) {
        if isOutOfChina(lat: lat, lon: lon) {
            return (lat, lon)
        }
        var wLat = lat
        var wLon = lon
        for _ in 0..<30 {
            let g = wgs84ToGcj02(lat: wLat, lon: wLon)
            let dLat = g.lat - lat
            let dLon = g.lon - lon
            wLat -= dLat
            wLon -= dLon
            if abs(dLat) < 1e-12 && abs(dLon) < 1e-12 {
                break
            }
        }
        return (wLat, wLon)
    }
}
