// RefreshGate 的单元测试：验证定位/恢复操作后过期刷新结果被丢弃、刷新期间的操作会触发重刷。

import Foundation

@main
struct RefreshGateTests {
    static var failures = 0

    static func expect(_ cond: Bool, _ name: String) {
        if cond {
            print("✓ \(name)")
        } else {
            failures += 1
            print("✗ \(name)")
        }
    }

    static func main() {
        // 1. 正常刷新：begin 得到令牌，finish 采用；进行中再次 refresh 记为待刷新
        var g = RefreshGate()
        let t1 = g.begin()!
        expect(g.begin() == nil, "刷新进行中再次 refresh 不会并发启动")
        expect(g.finish(t1) == .apply, "无操作时刷新结果被采用")
        expect(g.takePending(), "进行中收到的 refresh 请求被记为待刷新")
        expect(!g.takePending(), "待刷新标记取一次后清除")

        // 2. 刷新进行中用户点了“恢复真实位置”：操作完成后结果作废，
        //    操作完成时发起的 refresh 记为待刷新，过期结果结束后立即重刷
        g = RefreshGate()
        let t2 = g.begin()!
        g.invalidate()
        expect(g.begin() == nil, "过期刷新未结束前，操作完成后的 refresh 不会并发启动")
        expect(g.finish(t2) == .discard, "恢复操作完成后，之前发起的刷新结果被丢弃")
        expect(g.takePending(), "操作完成后的 refresh 被记为待刷新")
        let t2b = g.begin()!
        expect(g.finish(t2b) == .apply, "重刷得到的是操作完成后的最新状态")

        // 3. 操作完成后新发起的刷新正常采用
        let t3 = g.begin()!
        expect(g.finish(t3) == .apply, "操作完成后发起的刷新结果被采用")

        // 4. 连续多次操作后过期结果仍被丢弃
        g = RefreshGate()
        let t4 = g.begin()!
        g.invalidate()
        g.invalidate()
        expect(g.finish(t4) == .discard, "多次操作后过期结果仍被丢弃")

        // 5. 过期丢弃后可以立即重新发起刷新并采用结果
        let t5 = g.begin()!
        expect(g.finish(t5) == .apply, "丢弃后重新发起的刷新结果被采用")

        if failures > 0 {
            print("\(failures) 项失败")
            exit(1)
        }
        print("全部通过")
    }
}
