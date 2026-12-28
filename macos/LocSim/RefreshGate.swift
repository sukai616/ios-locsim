// 刷新结果的时效性控制：同一时间只允许一个刷新在跑，且定位/恢复操作完成后
// 之前发起的刷新结果视为过期，需要丢弃并重新刷新。

enum RefreshOutcome {
    case apply
    case discard
}

struct RefreshGate {
    /// 每次定位/恢复操作完成时递增；刷新发起时记录当时的 epoch 作为令牌
    private(set) var epoch = 0
    private(set) var inFlight = false
    /// 刷新进行中又收到了刷新请求
    private var pending = false

    /// 发起一次刷新：返回本次刷新的令牌；已有刷新在跑时返回 nil 并记为待刷新
    mutating func begin() -> Int? {
        if inFlight {
            pending = true
            return nil
        }
        inFlight = true
        return epoch
    }

    /// 刷新结束：令牌与当前 epoch 不一致说明期间有定位操作完成，结果已过期。
    /// 待刷新标记保持不动，由调用方通过 takePending() 决定是否立即重刷。
    mutating func finish(_ token: Int) -> RefreshOutcome {
        inFlight = false
        return token == epoch ? .apply : .discard
    }

    /// 取出并清除“刷新期间收到过刷新请求”的标记
    mutating func takePending() -> Bool {
        let p = pending
        pending = false
        return p
    }

    /// 定位/恢复操作完成：让之前发起的刷新结果全部失效
    mutating func invalidate() {
        epoch &+= 1
    }
}
