// 监听 macOS 系统的 usbmuxd 守护进程（/var/run/usbmuxd）的设备上线/下线推送。
// usbmuxd 对所有连接通道的设备都会推送 Attach/Detach：
//   - 数据线（USB）连接的手机
//   - Wi-Fi 网络连接的手机（例如本项目的 iPhone14pro）
// 所以不依赖定时轮询，平时没有网络请求，设备连上或断开几秒内就能主动刷新列表。

import Foundation

final class UsbMuxWatcher {
    private let onChange: (String, String) -> Void
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var stopped = false

    /// - Parameter onChange: 回调参数为（事件类型 Attached/Detached, 设备 UDID）
    init(onChange: @escaping (String, String) -> Void) {
        self.onChange = onChange
    }

    func start() {
        Thread.detachNewThread { [weak self] in
            self?.runLoopForever()
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        lock.unlock()
    }

    private func setFd(_ value: Int32) {
        lock.lock()
        fd = value
        lock.unlock()
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func runLoopForever() {
        while !isStopped() {
            autoreleasepool {
                if !connectAndListen() {
                    // 连接失败（例如系统尚未就绪），休息 3 秒重试
                    Thread.sleep(forTimeInterval: 3.0)
                }
            }
        }
    }

    private func connectAndListen() -> Bool {
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        if sock < 0 { return false }
        setFd(sock)
        defer {
            close(sock)
            setFd(-1)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = "/var/run/usbmuxd"
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            for (i, b) in bytes.enumerated() where i < raw.count - 1 {
                ptr[i] = b
            }
            ptr[bytes.count] = 0
        }
        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(sock, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if ok != 0 { return false }

        // 1. 发送 Listen 请求（16 字节小端帧头 + XML plist）
        let request: [String: Any] = [
            "MessageType": "Listen",
            "ProgName": "LocSim",
            "ClientVersionString": "usbmuxd-471.8.1",
            "kLibUSBMuxVersion": 3,
        ]
        guard let payload = try? PropertyListSerialization.data(fromPropertyList: request, format: .xml, options: 0) else {
            return false
        }
        var header: [UInt32] = [
            UInt32(16 + payload.count), // Length（含 16 字节头）
            1,                          // Version
            8,                          // Request：plist 格式（非 plist 格式是 11）
            1,                          // Tag
        ]
        var packet = Data(bytes: &header, count: 16)
        packet.append(payload)
        if !writeAll(sock, packet) { return false }

        // 2. 读第一帧确认响应（Result=0 表示成功）
        guard let first = readFrame(sock) else { return false }
        if let dict = plistDict(first), let result = dict["Number"] as? Int, result != 0 {
            return false
        }

        // 3. 持续阻塞读取服务端推送（没有事件时完全不产生流量和 CPU）
        var idleSince = Date()
        while !isStopped() {
            // 设置 60 秒接收超时：每 60 秒确认一次连接还活着，发现断开则重连（防止 usbmuxd 重启后永久挂死）
            var tv = timeval(tv_sec: 60, tv_usec: 0)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            guard let frame = readFrame(sock) else {
                // 超时（EAGAIN）只是本轮没有事件，继续听；其它错误则重连
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    idleSince = Date()
                    continue
                }
                return false
            }
            _ = idleSince
            if let dict = plistDict(frame),
               let type = dict["MessageType"] as? String,
               type == "Attached" || type == "Detached" {
                let props = dict["Properties"] as? [String: Any]
                let udid = (props?["SerialNumber"] as? String) ?? ""
                DispatchQueue.main.async {
                    self.onChange(type, udid)
                }
            }
        }
        return true
    }

    private func writeAll(_ sock: Int32, _ data: Data) -> Bool {
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var written = 0
            while written < data.count {
                let n = write(sock, base.advanced(by: written), data.count - written)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                written += n
            }
            return true
        }
    }

    private func readExact(_ sock: Int32, _ count: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: count)
        var readBytes = 0
        while readBytes < count {
            let n = read(sock, &buf[readBytes], count - readBytes)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            readBytes += n
        }
        return Data(buf)
    }

    private func readFrame(_ sock: Int32) -> Data? {
        guard let head = readExact(sock, 16) else { return nil }
        let len: UInt32 = head.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        guard len >= 16, len <= 16 * 1024 * 1024 else { return nil }
        let bodyLen = Int(len) - 16
        if bodyLen == 0 { return Data() }
        return readExact(sock, bodyLen)
    }

    private func plistDict(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }
}
