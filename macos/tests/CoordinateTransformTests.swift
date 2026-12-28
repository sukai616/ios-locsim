// CoordinateTransform 的单元测试：已知向量、往返误差、范围外不变、偏差量级。

import Foundation

@main
struct CoordinateTransformTests {
    static var failures = 0

    static func expect(_ cond: Bool, _ name: String) {
        if cond {
            print("✓ \(name)")
        } else {
            failures += 1
            print("✗ \(name)")
        }
    }

    /// 两点间球面距离（米），用于检查偏差量级
    static func distance(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let r = 6371000.0
        let p1 = lat1 * .pi / 180, p2 = lat2 * .pi / 180
        let dp = p2 - p1, dl = (lon2 - lon1) * .pi / 180
        let h = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * r * asin(sqrt(h))
    }

    static func main() {
        // 1. 已知向量（coordtransform 参考值）
        let g = CoordinateTransform.wgs84ToGcj02(lat: 39.915, lon: 116.404)
        expect(abs(g.lat - 39.91640428150164) < 1e-9 && abs(g.lon - 116.41024449916938) < 1e-9,
               "wgs84ToGcj02(39.915, 116.404) 与参考值一致")
        let w = CoordinateTransform.gcj02ToWgs84(lat: 39.915, lon: 116.404)
        expect(abs(w.lat - 39.913596235609404) < 1e-9 && abs(w.lon - 116.39775575457485) < 1e-9,
               "gcj02ToWgs84(39.915, 116.404) 与参考值一致")

        // 2. 大陆以外不偏移（纽约、伦敦、东京、悉尼）
        for (lat, lon) in [(40.7128, -74.0060), (51.5074, -0.1278), (35.6762, 139.6503), (-33.8688, 151.2093)] {
            let a = CoordinateTransform.wgs84ToGcj02(lat: lat, lon: lon)
            let b = CoordinateTransform.gcj02ToWgs84(lat: lat, lon: lon)
            expect(a.lat == lat && a.lon == lon && b.lat == lat && b.lon == lon,
                   "大陆以外不偏移 (\(lat), \(lon))")
        }

        // 3. 往返误差：大陆范围内取网格点，WGS→GCJ→WGS 与 GCJ→WGS→GCJ 都应回到原点（误差 < 1e-9 度，约 0.1 毫米）
        var maxRoundTrip = 0.0
        for latI in 18...53 {
            for lonI in 74...134 {
                let lat = Double(latI) + 0.37
                let lon = Double(lonI) + 0.61
                let g1 = CoordinateTransform.wgs84ToGcj02(lat: lat, lon: lon)
                let back1 = CoordinateTransform.gcj02ToWgs84(lat: g1.lat, lon: g1.lon)
                maxRoundTrip = max(maxRoundTrip, abs(back1.lat - lat), abs(back1.lon - lon))
                let w1 = CoordinateTransform.gcj02ToWgs84(lat: lat, lon: lon)
                let back2 = CoordinateTransform.wgs84ToGcj02(lat: w1.lat, lon: w1.lon)
                maxRoundTrip = max(maxRoundTrip, abs(back2.lat - lat), abs(back2.lon - lon))
            }
        }
        expect(maxRoundTrip < 1e-9, "大陆网格点往返误差 < 1e-9 度（实际 \(maxRoundTrip)）")

        // 4. 偏差量级：主要城市 GCJ-02 相对 WGS-84 的偏移应在 100~700 米之间（不转换直接下发就是这个偏差）
        let cities: [(String, Double, Double)] = [
            ("北京", 39.9042, 116.4074), ("上海", 31.2304, 121.4737), ("西安", 34.3706, 108.8596),
            ("成都", 30.5728, 104.0668), ("深圳", 22.5431, 114.0579), ("哈尔滨", 45.8038, 126.5350),
            ("乌鲁木齐", 43.8256, 87.6168), ("昆明", 25.0389, 102.7183), ("三亚", 18.2528, 109.5119),
            ("拉萨", 29.6500, 91.1000),
        ]
        for (name, lat, lon) in cities {
            let g = CoordinateTransform.wgs84ToGcj02(lat: lat, lon: lon)
            let d = distance(lat1: lat, lon1: lon, lat2: g.lat, lon2: g.lon)
            expect(d > 100 && d < 700, "\(name) 偏移量级 100~700 米（实际 \(Int(d)) 米）")
        }
        // 北京：GCJ-02 位于 WGS-84 的东北方向
        let bj = CoordinateTransform.wgs84ToGcj02(lat: 39.9042, lon: 116.4074)
        expect(bj.lat > 39.9042 && bj.lon > 116.4074, "北京 GCJ-02 相对 WGS-84 位于东北方向")

        // 5. 用户实际案例：地图点击 34.367014, 108.858294（GCJ-02）换算成设备坐标应约偏移 450 米
        let u = CoordinateTransform.gcj02ToWgs84(lat: 34.367014, lon: 108.858294)
        expect(abs(u.lat - 34.36854457040294) < 1e-9 && abs(u.lon - 108.8536748339228) < 1e-9,
               "上班打卡点换算结果正确")
        let d = distance(lat1: 34.367014, lon1: 108.858294, lat2: u.lat, lon2: u.lon)
        expect(d > 400 && d < 500, "上班打卡点偏差约 450 米（实际 \(Int(d)) 米）")
        let back = CoordinateTransform.wgs84ToGcj02(lat: u.lat, lon: u.lon)
        expect(abs(back.lat - 34.367014) < 1e-9 && abs(back.lon - 108.858294) < 1e-9,
               "换算后再转回地图坐标与选点一致")

        if failures > 0 {
            print("\(failures) 项失败")
            exit(1)
        }
        print("全部通过")
    }
}
