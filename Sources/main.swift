import Cocoa
import CoreAudio
import ApplicationServices

// ============================================================
// MiVolume v2 — 用 WiFi 控制 REDMI 显示器音量
//
// 显示器是 Xiaomi HyperOS 设备，在 6095 端口跑 MiTV Assistant Server：
//   GET /controller?action=getvolume                      → {"volume":N,"maxVolume":100}
//   GET /controller?action=keyevent&keycode=volumeup      → 音量 +1
//   GET /controller?action=keyevent&keycode=volumedown    → 音量 -1
// 音频仍然走 USB-C/DP（无损数字），只是音量指令走局域网 HTTP。
// 不使用蓝牙，所以不会触发显示器的“蓝牙音乐”界面。
// ============================================================

let kStep = 3                            // 每次按键调几级（显示器是 0-100 刻度；实测每次 HTTP 约 70ms）
let kHTTPPort = 6095
let kAudioTargetKeyword = "Mi Monitor"   // 真正出声的音频设备名关键字
let kBonjourService = "_airkan._tcp."

// MARK: - 诊断日志

let kLogPath = ("~/Library/Logs/MiVolume.log" as NSString).expandingTildeInPath

/// 日志一律异步写：dbg 会被事件 tap 回调调用，那里做文件 IO 会拖慢事件泵，
/// 系统等不到回调就判定 tap超时并禁用（音量键彻底失灵）。串行队列同时避免多线程写坏文件。
private let kLogQueue = DispatchQueue(label: "io.github.kyrie-young-wq.mivolume.log", qos: .utility)

func dbg(_ msg: String) {
    let line = "\(Date()): \(msg)\n"
    kLogQueue.async { writeLogLine(line) }
}

private func writeLogLine(_ line: String) {
    let fm = FileManager.default
    // 目录不存在就建（~/Library/Logs 一般已存在）
    let dir = (kLogPath as NSString).deletingLastPathComponent
    if !fm.fileExists(atPath: dir) {
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }
    // 超过 2MB 轮转一份，避免长期运行无限增长
    if let attrs = try? fm.attributesOfItem(atPath: kLogPath),
       let size = attrs[.size] as? NSNumber, size.intValue > 2_000_000 {
        try? fm.removeItem(atPath: kLogPath + ".old")
        try? fm.moveItem(atPath: kLogPath, toPath: kLogPath + ".old")
    }
    if let h = FileHandle(forWritingAtPath: kLogPath) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile()
    } else {
        try? line.write(toFile: kLogPath, atomically: true, encoding: .utf8)
    }
}

// MARK: - CoreAudio：判断当前输出是不是这台显示器

func propAddr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

func deviceName(_ id: AudioDeviceID) -> String {
    var a = propAddr(kAudioObjectPropertyName)
    var s = UInt32(MemoryLayout<CFString?>.size)
    var n: CFString?
    let e = withUnsafeMutablePointer(to: &n) { AudioObjectGetPropertyData(id, &a, 0, nil, &s, $0) }
    return e == noErr ? ((n as String?) ?? "") : ""
}

func defaultOutputDevice() -> AudioDeviceID {
    var a = propAddr(kAudioHardwarePropertyDefaultOutputDevice)
    var d = AudioDeviceID(0)
    var s = UInt32(MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s, &d)
    return d
}

func isDisplayAudioActive() -> Bool {
    deviceName(defaultOutputDevice()).contains(kAudioTargetKeyword)
}

// MARK: - 极简 HTTP GET（BSD socket，绕开系统代理与 ATS）

func httpGet(host: String, port: Int, path: String, timeout: TimeInterval = 2.0) -> String? {
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &res) == 0, let info = res else { return nil }
    defer { freeaddrinfo(res) }

    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    // 显示器在 connect 后立刻 RST 时，向已关闭的 socket 写会触发 SIGPIPE 直接杀掉进程
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

    // 非阻塞 connect + poll：SO_SNDTIMEO **不限制** connect，实测黑洞地址会挂满 75 秒，
    // 那段时间若发生在主线程，事件 tap 会被系统判超时禁用（音量键完全失灵）。
    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    if connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) != 0 {
        guard errno == EINPROGRESS else { return nil }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, Int32(timeout * 1000)) > 0 else { return nil }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0, err == 0 else { return nil }
    }
    _ = fcntl(fd, F_SETFL, flags)

    // connect 之后对读写再兜一层超时
    var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    let req = "GET \(path) HTTP/1.1\r\nHost: \(host):\(port)\r\nConnection: close\r\n\r\n"
    let reqBytes = Array(req.utf8)
    var sent = 0
    while sent < reqBytes.count {
        let n = reqBytes.withUnsafeBytes { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            return send(fd, base.advanced(by: sent), reqBytes.count - sent, 0)
        }
        if n > 0 { sent += n; continue }
        if n < 0 && errno == EINTR { continue }
        return nil          // 对端已关闭 / 发送失败，不再写
    }

    var data = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        let n = read(fd, &buf, buf.count)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { break }
        data.append(contentsOf: buf[0..<n])
        if data.count > 16384 { break }
        if Date() > deadline { break }
    }
    guard let str = String(data: data, encoding: .utf8) else { return nil }
    if let r = str.range(of: "\r\n\r\n") { return String(str[r.upperBound...]) }
    return str
}

// MARK: - 音量响应解析

/// 从 getvolume 响应里取整数字段（容忍冒号后空格，固件一旦改成 `"volume": 28` 也不会解析失败）
func parseIntField(_ body: String, _ key: String) -> Int? {
    guard let r = body.range(of: "\"\(key)\"") else { return nil }
    var rest = body[r.upperBound...]
    rest = rest.drop { $0 == " " || $0 == "\t" }
    guard rest.first == ":" else { return nil }
    rest = rest.dropFirst().drop { $0 == " " || $0 == "\t" }
    let digits = rest.prefix { $0.isNumber }
    return digits.isEmpty ? nil : Int(digits)
}

/// 校验这真的是显示器的音量接口：能解析出 volume 且 status==0。
/// 只判断"连得上"是不够的——连接后立刻 RST 的假服务、错误页都会返回空 body。
func fetchVolume(host: String) -> (volume: Int, maxVolume: Int)? {
    guard let body = httpGet(host: host, port: kHTTPPort, path: "/controller?action=getvolume") else { return nil }
    guard let v = parseIntField(body, "volume") else { return nil }
    if let s = parseIntField(body, "status"), s != 0 { return nil }
    return (v, parseIntField(body, "maxVolume") ?? 100)
}

// MARK: - 网络发现工具（SSDP / 网段扫描）

func localIPv4() -> String? {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
    defer { freeifaddrs(ifaddr) }
    var ptr: UnsafeMutablePointer<ifaddrs>? = first
    while let p = ptr {
        let ifa = p.pointee
        if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
            let name = String(cString: ifa.ifa_name)
            if name.hasPrefix("en") {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if !ip.hasPrefix("169.254"), ip != "127.0.0.1" { return ip }
                }
            }
        }
        ptr = ifa.ifa_next
    }
    return nil
}

/// 快速 TCP 探测：能连上 6095 就算候选
func tcpProbe(host: String, port: Int, timeout: TimeInterval = 0.4) -> Bool {
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &res) == 0, let info = res else { return false }
    defer { freeaddrinfo(res) }
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }

    let flags = fcntl(fd, F_GETFL, 0)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    let rc = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
    if rc == 0 { return true }
    if errno != EINPROGRESS { return false }

    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    let ready = poll(&pfd, 1, Int32(timeout * 1000))
    guard ready > 0 else { return false }

    var err: Int32 = 0
    var len = socklen_t(MemoryLayout<Int32>.size)
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
    return err == 0
}

/// SSDP 组播找一个跑 6095 的显示器
func ssdpDiscover(timeout: TimeInterval = 2.0) -> String? {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    let msg = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: ssdp:all\r\n\r\n"
    var dest = sockaddr_in()
    dest.sin_family = sa_family_t(AF_INET)
    dest.sin_port = in_port_t(1900).bigEndian
    inet_pton(AF_INET, "239.255.255.250", &dest.sin_addr)
    let sent = withUnsafePointer(to: &dest) { ptr -> Int in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            msg.withCString { cs in
                sendto(fd, cs, strlen(cs), 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
    guard sent > 0 else { return nil }

    let deadline = Date().addingTimeInterval(timeout)
    var buf = [UInt8](repeating: 0, count: 2048)
    while Date() < deadline {
        let n = recv(fd, &buf, buf.count, 0)
        if n <= 0 { break }
        let text = String(bytes: buf[0..<n], encoding: .utf8) ?? ""
        // SSDP 头按规范不区分大小写：设备可能发 `Location:` / `LOCATION:`
        if let r = text.lowercased().range(of: "location:") {
            var rest = text[r.upperBound...]
            rest = rest.drop { $0 == " " || $0 == "\t" }
            if let h = rest.range(of: "://") { rest = rest[h.upperBound...] }
            if let end = rest.firstIndex(where: { $0 == ":" || $0 == "/" || $0 == "\r" || $0 == "\n" }) {
                let ip = String(rest[..<end])
                if ip.contains("."), fetchVolume(host: ip) != nil { return ip }
            }
        }
    }
    return nil
}

/// 扫本机 /24 网段找 6095
func scanSubnet() -> String? {
    guard let ip = localIPv4() else { return nil }
    let parts = ip.split(separator: ".").compactMap { Int($0) }
    guard parts.count == 4 else { return nil }
    let prefix = "\(parts[0]).\(parts[1]).\(parts[2])."
    let lock = NSLock()
    var found: String?
    let queue = DispatchQueue(label: "scan", attributes: .concurrent)
    let group = DispatchGroup()
    // 并发上限：253 个同时探测会撞上 launchd 的 256 fd 软限制（基线约 32 个 fd 已占用）
    let gate = DispatchSemaphore(value: 24)
    for i in 1...254 {
        let candidate = prefix + String(i)
        if candidate == ip { continue }
        group.enter()
        queue.async {
            defer { group.leave() }
            lock.lock(); let stop = found != nil; lock.unlock()
            if stop { return }
            gate.wait()
            let ok = tcpProbe(host: candidate, port: kHTTPPort)
            gate.signal()
            if ok {
                lock.lock()
                if found == nil { found = candidate }
                lock.unlock()
            }
        }
    }
    _ = group.wait(timeout: .now() + 6)
    return found
}

// MARK: - Bonjour 发现显示器

final class BonjourFinder: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var onFound: ((String) -> Void)?
    private var timeoutTimer: Timer?

    func find(timeout: TimeInterval = 5, onFound: @escaping (String) -> Void) {
        self.onFound = onFound
        browser.delegate = self
        browser.searchForServices(ofType: kBonjourService, inDomain: "local.")
        timeoutTimer?.invalidate()
        timeoutTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            self?.stop()
        }
    }

    private func stop() {
        browser.stop()
        timeoutTimer?.invalidate()
        timeoutTimer = nil
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        service.delegate = self
        service.resolve(withTimeout: 4)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let addrs = sender.addresses else { return }
        for data in addrs {
            let ip = data.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) -> String? in
                guard let base = ptr.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return nil }
                guard base.pointee.sa_family == UInt8(AF_INET) else { return nil }
                let sin = ptr.baseAddress!.assumingMemoryBound(to: sockaddr_in.self)
                var addr = sin.pointee.sin_addr
                var out = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &addr, &out, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
                return String(cString: out)
            }
            if let ip = ip, !ip.isEmpty {
                dbg("Bonjour 解析到显示器 \(sender.name) → \(ip)")
                stop()
                onFound?(ip)
                return
            }
        }
    }
}

// MARK: - 显示器音量控制（HTTP）

final class MonitorHTTP {
    private(set) var host: String = ""
    private(set) var reachable = false
    private(set) var volume: Int = 30
    private(set) var muted = false
    private(set) var restoreVolume: Int = 30
    private(set) var maxVolume: Int = 100

    private let workQueue = DispatchQueue(label: "io.github.kyrie-young-wq.mivolume.http", qos: .userInitiated)
    private let lock = NSLock()
    private var pending = 0
    private var draining = false
    private var discovering = false
    private var finder: BonjourFinder?

    var onStateChange: (() -> Void)?

    // MARK: 设备发现

    private func adopt(_ ip: String) {
        host = ip
        reachable = true
        UserDefaults.standard.set(ip, forKey: "monitorHost")
        refreshVolume()
        dbg("已连接显示器 \(ip)，音量 \(volume)")
        DispatchQueue.main.async { self.onStateChange?() }
    }

    func startDiscovery() {
        // 兜底：发现路径含阻塞式网络调用（probe / refreshVolume），任何主线程调用都切到后台
        if Thread.isMainThread {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.startDiscovery() }
            return
        }
        // 单飞：离线时定时器 / 按键 / 菜单都会触发发现，不做保护会叠加成扫描风暴
        lock.lock()
        if discovering { lock.unlock(); return }
        discovering = true
        lock.unlock()

        let cached = UserDefaults.standard.string(forKey: "monitorHost") ?? ""
        if !cached.isEmpty, probe(cached) {
            host = cached
            reachable = true
            refreshVolume()
            dbg("已连接显示器 \(cached)（缓存命中），音量 \(volume)")
            onStateChange?()
            finishDiscovery()
            return
        }
        if !cached.isEmpty { dbg("缓存 IP \(cached) 不可达，开始重新发现") }

        workQueue.async { [weak self] in
            guard let self = self else { return }
            defer { self.finishDiscovery() }
            // 1) SSDP 组播（最快，1~2 秒）
            dbg("尝试 SSDP 发现…")
            if let ip = ssdpDiscover(), self.probe(ip) { self.adopt(ip); return }
            // 2) 扫本机 /24 网段（较可靠）
            dbg("SSDP 未找到，扫描局域网…")
            if let ip = scanSubnet(), self.probe(ip) { self.adopt(ip); return }
            // 3) Bonjour 兜底（需要主线程 run loop）
            dbg("扫描未找到，尝试 Bonjour…")
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let f = BonjourFinder()
                self.finder = f
                f.find { [weak self] ip in
                    guard let self = self else { return }
                    self.workQueue.async {
                        if self.probe(ip) { self.adopt(ip) }
                    }
                }
            }
        }
    }

    private func finishDiscovery() {
        lock.lock(); discovering = false; lock.unlock()
    }

    private func probe(_ h: String) -> Bool {
        // 必须校验响应内容：只判断"连得上"会让任何开了 6095 端口的设备（甚至连接后立刻 RST 的假服务）通过
        fetchVolume(host: h) != nil
    }

    func rediscover() {
        UserDefaults.standard.removeObject(forKey: "monitorHost")
        reachable = false
        host = ""
        onStateChange?()
        startDiscovery()
    }

    // MARK: 读音量

    @discardableResult
    func refreshVolume() -> Int? {
        guard !host.isEmpty else { return nil }
        guard let r = fetchVolume(host: host) else {
            if reachable { reachable = false; onStateChange?() }
            return nil
        }
        reachable = true
        lock.lock()
        volume = r.volume
        maxVolume = r.maxVolume
        let idle = (pending == 0)
        lock.unlock()
        // 静音是"用户意图"：若外部（遥控器/手机）把音量改回来，就撤销静音意图，
        // 否则再按一次静音会执行"恢复到旧值"，反而把音量调低
        if muted && r.volume > 0 && idle {
            muted = false
            restoreVolume = r.volume
            onStateChange?()
        }
        return r.volume
    }

    // MARK: 改音量（差值排队，串行发给显示器）

    /// 用户想要的目标音量（含还没发出去的增量）。HUD/菜单显示这个，而不是设备已确认值。
    var desiredVolume: Int {
        lock.lock(); defer { lock.unlock() }
        return max(0, min(maxVolume, volume + pending))
    }

    func change(by steps: Int) {
        guard steps != 0 else { return }
        lock.lock()
        pending += steps
        let target = max(0, min(maxVolume, volume + pending))
        pending = target - volume
        lock.unlock()
        drain()
    }

    /// 绝对目标：直接算"还差多少"，不被未发完的 pending 叠加放大（滑块/取消静音用这个）
    func setTo(_ target: Int) {
        lock.lock()
        let t = max(0, min(maxVolume, target))
        pending = t - volume
        lock.unlock()
        drain()
    }

    private func drain() {
        lock.lock()
        if draining { lock.unlock(); return }
        draining = true
        lock.unlock()

        workQueue.async { [weak self] in
            guard let self = self else { return }
            while true {
                self.lock.lock()
                if self.pending == 0 { self.lock.unlock(); break }
                let step = self.pending > 0 ? 1 : -1
                self.pending -= step
                self.volume = max(0, min(self.maxVolume, self.volume + step))
                let host = self.host
                self.lock.unlock()

                let key = step > 0 ? "volumeup" : "volumedown"
                let body = httpGet(host: host, port: kHTTPPort,
                                   path: "/controller?action=keyevent&keycode=\(key)")
                if body == nil {
                    self.reachable = false
                    self.lock.lock(); self.pending = 0; self.lock.unlock()
                    DispatchQueue.main.async { self.onStateChange?() }
                    break
                }
            }
            self.lock.lock(); self.draining = false; self.lock.unlock()
            self.refreshVolume()
            DispatchQueue.main.async { self.onStateChange?() }
        }
    }

    // MARK: 静音

    func toggleMute() {
        if muted {
            muted = false
            setTo(restoreVolume)
        } else {
            restoreVolume = desiredVolume      // 记"用户想要的值"，不是正在下降中的确认值
            muted = true
            setTo(0)
        }
        onStateChange?()
    }

    /// 解除静音标记（任何调音动作顺带清掉），并丢弃残余的下降增量，
    /// 否则静音过程中按音量+会被还没发完的负数 pending 吃掉，用户感觉"按了没反应"
    func clearMute() {
        muted = false
        restoreVolume = volume
        lock.lock(); pending = 0; lock.unlock()
    }
}

// MARK: - 音量 HUD

final class VolumeHUD {
    private var panel: NSPanel?
    private var hideTimer: Timer?

    func show(volume: Int, muted: Bool, available: Bool) {
        let w: CGFloat = 260, h: CGFloat = 90
        let screen = NSScreen.main?.visibleFrame ?? .zero
        let origin = NSPoint(x: screen.midX - w / 2, y: screen.minY + 120)

        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.level = .statusBar
            p.ignoresMouseEvents = true
            p.hasShadow = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let v = HUDView(frame: NSRect(x: 0, y: 0, width: w, height: h))
            v.autoresizingMask = [.width, .height]
            p.contentView = v
            panel = p
        }
        panel?.setFrameOrigin(origin)
        (panel?.contentView as? HUDView)?.update(volume: volume, muted: muted, available: available)
        panel?.alphaValue = 1
        panel?.orderFrontRegardless()

        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 1.4, repeats: false) { [weak self] _ in
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                self?.panel?.animator().alphaValue = 0
            } completionHandler: {
                self?.panel?.orderOut(nil)
            }
        }
    }
}

final class HUDView: NSView {
    private var volume: Int = 0
    private var muted = false
    private var available = true

    func update(volume: Int, muted: Bool, available: Bool) {
        self.volume = volume
        self.muted = muted
        self.available = available
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 18, yRadius: 18).fill()

        let iconName: String
        if !available { iconName = "wifi.exclamationmark" }
        else if muted || volume <= 0 { iconName = "speaker.slash.fill" }
        else if volume < 34 { iconName = "speaker.wave.1.fill" }
        else if volume < 67 { iconName = "speaker.wave.2.fill" }
        else { iconName = "speaker.wave.3.fill" }

        if let img = NSImage(systemSymbolName: iconName, accessibilityDescription: nil) {
            // template 图像在手工 draw 时不会被 NSColor 染色，必须用 paletteColors，
            // 否则黑底上画黑色图标 = 看不见（实测亮像素 0）
            let base = NSImage.SymbolConfiguration(pointSize: 22, weight: .medium)
            let cfg = base.applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
            let sized = img.withSymbolConfiguration(cfg) ?? img
            sized.draw(in: NSRect(x: 20, y: 50, width: 26, height: 24))
        }

        let text: String
        if !available { text = "显示器未联网" }
        else if muted { text = "静音" }
        else { text = "\(volume)%" }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        (text as NSString).draw(at: NSPoint(x: 58, y: 54), withAttributes: attrs)

        let barRect = NSRect(x: 20, y: 22, width: bounds.width - 40, height: 8)
        NSColor.white.withAlphaComponent(0.22).setFill()
        NSBezierPath(roundedRect: barRect, xRadius: 4, yRadius: 4).fill()
        let frac = muted ? 0 : CGFloat(max(0, min(100, volume))) / 100.0
        if available && frac > 0 {
            var fill = barRect
            fill.size.width = max(6, barRect.width * frac)
            NSColor.white.setFill()
            NSBezierPath(roundedRect: fill, xRadius: 4, yRadius: 4).fill()
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let backend = MonitorHTTP()
    private let hud = VolumeHUD()
    private var eventTap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var tapWatchdog: Timer?
    private var slider: NSSlider?
    private var percentLabel: NSTextField?
    private var statusLabel: NSMenuItem?
    private var permissionTimer: Timer?
    private var offlineTicks = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        if let bid = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                .filter { $0.processIdentifier != getpid() }
            if !others.isEmpty {
                NSLog("[MiVolume] 已有实例在运行，退出")
                NSApp.terminate(nil)
                return
            }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.toolTip = "REDMI 显示器音量（WiFi）"
        buildMenu()
        refreshUI()

        backend.onStateChange = { [weak self] in
            DispatchQueue.main.async { self?.refreshUI() }
        }

        // 顺序很关键：先装事件拦截，再做网络发现。发现路径里的 probe/refreshVolume 是阻塞式
        // 网络调用（旧实现的阻塞 connect 在黑洞地址上会挂 75 秒），放在装 tap 之前会让音量键整段失灵。
        installEventTap()
        startPermissionWatch()

        DispatchQueue.global(qos: .userInitiated).async { self.backend.startDiscovery() }

        // 每 10 秒对一次真实值（用遥控器改过也能同步）；掉线时改成 30 秒一次的退避重发现
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let unreachable = self.backend.host.isEmpty || !self.backend.reachable
            var doDiscover = false
            if unreachable {
                self.offlineTicks += 1
                doDiscover = (self.offlineTicks % 3 == 1)     // 每 3 个 tick 才扫一次
            } else {
                self.offlineTicks = 0
            }
            DispatchQueue.global(qos: .utility).async {
                if unreachable {
                    if doDiscover { self.backend.startDiscovery() }
                } else {
                    self.backend.refreshVolume()
                }
                DispatchQueue.main.async { self.refreshUI() }
            }
        }
    }

    // ---- 辅助功能权限 ----

    private func startPermissionWatch() {
        guard !AXIsProcessTrusted() else { return }
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            if AXIsProcessTrusted() {
                t.invalidate()
                self.permissionTimer = nil
                self.installEventTap()
                dbg("已获得辅助功能权限，事件拦截已重建")
            }
        }
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // ---- 音量 ----

    private func iconImage(for volume: Int, muted: Bool) -> NSImage? {
        let name: String
        if muted || volume <= 0 { name = "speaker.slash.fill" }
        else if volume < 34 { name = "speaker.wave.1.fill" }
        else if volume < 67 { name = "speaker.wave.2.fill" }
        else { name = "speaker.wave.3.fill" }
        return NSImage(systemSymbolName: name, accessibilityDescription: "显示器音量")
    }

    private func applyStep(_ step: Int) {
        dbg("applyStep \(step) reachable=\(backend.reachable) host=\(backend.host) vol=\(backend.volume) desired=\(backend.desiredVolume)")
        guard backend.reachable else {
            hud.show(volume: 0, muted: false, available: false)
            backend.startDiscovery()          // 内部会切到后台队列，不阻塞主线程
            return
        }
        if backend.muted { backend.clearMute() }
        backend.change(by: step)
        hud.show(volume: backend.desiredVolume, muted: backend.muted, available: true)
        refreshUI()
    }

    private func toggleMute() {
        guard backend.reachable else {
            hud.show(volume: 0, muted: false, available: false)
            backend.startDiscovery()          // 与 applyStep 行为一致：掉线时也发起重新发现
            return
        }
        backend.toggleMute()
        hud.show(volume: backend.desiredVolume, muted: backend.muted, available: true)
        refreshUI()
    }

    private func refreshUI() {
        let v = backend.desiredVolume        // 显示目标值，滑动/连按不会"弹回已确认值"
        slider?.maxValue = Double(backend.maxVolume)
        slider?.doubleValue = Double(v)
        percentLabel?.stringValue = backend.muted ? "静音" : "\(v)%"
        statusItem.button?.image = iconImage(for: v, muted: backend.muted)
        statusItem.button?.image?.isTemplate = true
        statusLabel?.attributedTitle = NSAttributedString(
            string: backend.reachable ? "已连接 \(backend.host)" : "未发现显示器（请检查显示器 WiFi）",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor
            ])
    }

    // ---- 菜单 ----

    private func buildMenu() {
        let menu = NSMenu()

        let header = NSMenuItem(title: "REDMI 显示器音量", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let st = NSMenuItem(title: "…", action: nil, keyEquivalent: "")
        st.isEnabled = false
        statusLabel = st
        menu.addItem(st)

        let pct = NSMenuItem()
        let pctView = NSTextField(labelWithString: "\(backend.volume)%")
        pctView.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        pctView.alignment = .center
        pctView.frame = NSRect(x: 0, y: 0, width: 240, height: 20)
        pct.view = pctView
        percentLabel = pctView
        menu.addItem(pct)

        let sliderItem = NSMenuItem()
        let s = NSSlider(value: Double(backend.volume), minValue: 0, maxValue: 100,
                         target: self, action: #selector(sliderChanged(_:)))
        s.isContinuous = false      // 松手才应用，避免拖动刷几十个请求
        s.frame = NSRect(x: 16, y: 0, width: 208, height: 24)
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 30))
        holder.addSubview(s)
        sliderItem.view = holder
        slider = s
        menu.addItem(sliderItem)

        menu.addItem(.separator())

        let muteItem = NSMenuItem(title: "静音", action: #selector(menuMute), keyEquivalent: "m")
        muteItem.target = self
        menu.addItem(muteItem)

        let rediscover = NSMenuItem(title: "重新发现显示器", action: #selector(menuRediscover), keyEquivalent: "r")
        rediscover.target = self
        menu.addItem(rediscover)

        if !AXIsProcessTrusted() {
            let permItem = NSMenuItem(title: "授予辅助功能权限…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
            permItem.target = self
            menu.addItem(permItem)
        }

        menu.addItem(.separator())

        let loginItem = NSMenuItem(title: "开机自启动", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = isLoginEnabled() ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        menu.delegate = self
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshUI()
        DispatchQueue.global(qos: .utility).async {
            self.backend.refreshVolume()
            DispatchQueue.main.async { self.refreshUI() }
        }
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        let target = Int(sender.doubleValue.rounded())
        backend.clearMute()
        backend.setTo(target)
        hud.show(volume: target, muted: false, available: backend.reachable)
        refreshUI()
    }

    @objc private func menuMute() { toggleMute() }

    @objc private func menuRediscover() { backend.rediscover() }

    // ---- 事件拦截 ----

    private func installEventTap() {
        if eventTap != nil { return }
        let mask = CGEventMask(1 << NSEvent.EventType.systemDefined.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                          place: .headInsertEventTap,
                                          options: .defaultTap,
                                          eventsOfInterest: mask,
                                          callback: { _, type, event, refcon in
            guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
            let app = Unmanaged<AppDelegate>.fromOpaque(refcon).takeUnretainedValue()
            return app.handleEvent(type: type, event: event)
        }, userInfo: refcon) else {
            dbg("eventTap 创建失败 trusted=\(AXIsProcessTrusted())")
            return
        }
        dbg("eventTap 创建成功 trusted=\(AXIsProcessTrusted()) isMain=\(Thread.isMainThread)")
        eventTap = tap
        tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        // 看门狗：tap 被系统判定超时会自动禁用且不再自愈，每 2 秒强制重新启用
        tapWatchdog?.invalidate()
        tapWatchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, let t = self.eventTap else { return }
            if !CGEvent.tapIsEnabled(tap: t) {
                CGEvent.tapEnable(tap: t, enable: true)
                dbg("tap 之前是禁用状态，已重新启用")
            }
        }
    }

    /// 被本程序吞掉的“按下”记录（keyCode → 单调时钟纳秒）。抬起必须与其配对吞掉，
    /// 否则系统侧 ControlCenter 只收到 keyDown、收不到 keyUp，音量连发定时器永不停止
    /// —— 表现就是“音量自己飙到最大、音量条一直闪”。
    /// 用 DispatchTime 而不是 Date()：系统时间被 NTP 校正/手动改动时 Date 会跳，配对会失效。
    private var consumedKeyDowns: [Int: UInt64] = [:]

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // 中断期间可能丢抬起事件，清空配对记录，避免以后误吞别人的抬起
            consumedKeyDowns.removeAll()
            dbg("tap 被系统禁用(type=\(type.rawValue))，重新启用")
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type.rawValue == NSEvent.EventType.systemDefined.rawValue,
              let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }
        let data1 = ns.data1
        let keyCode = (data1 & 0xffff0000) >> 16
        let flags = data1 & 0x0000ffff
        let isDown = ((flags & 0xff00) >> 8) == 0x0a

        let now = DispatchTime.now().uptimeNanoseconds
        let pairWindow: UInt64 = 2_000_000_000        // 2 秒

        if !isDown {
            // 抬起：仅当对应的按下被我们吞掉（且 2 秒内）才吞掉，其余一律放行给系统
            if let t = consumedKeyDowns.removeValue(forKey: keyCode), now &- t < pairWindow {
                dbg("吞掉抬起 keyCode=\(keyCode)（与按下配对）")
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        // 只关心音量 +/- 和静音；其余媒体键（播放、快进…）直接放行，连日志都不写，
        // 减少事件线程上的工作量（tap 回调超时会被系统禁用）
        switch keyCode {
        case 0, 1, 7: break
        default: return Unmanaged.passUnretained(event)
        }

        dbg("收到媒体键 keyCode=\(keyCode)")
        // 只在默认输出确实是这台显示器时接管；插耳机/切设备自动放行
        guard isDisplayAudioActive() else {
            dbg("默认输出不是显示器，放行")
            return Unmanaged.passUnretained(event)
        }

        consumedKeyDowns[keyCode] = now
        switch keyCode {
        case 0:  DispatchQueue.main.async { self.applyStep(kStep) }
        case 1:  DispatchQueue.main.async { self.applyStep(-kStep) }
        default: DispatchQueue.main.async { self.toggleMute() }
        }
        return nil
    }

    // ---- 登录项 ----

    private var launchAgentPath: String {
        ("~/Library/LaunchAgents" as NSString).expandingTildeInPath + "/io.github.kyrie-young-wq.mivolume.plist"
    }

    private func isLoginEnabled() -> Bool {
        FileManager.default.fileExists(atPath: launchAgentPath)
    }

    @objc private func toggleLogin() {
        if isLoginEnabled() {
            try? FileManager.default.removeItem(atPath: launchAgentPath)
        } else {
            let dir = ("~/Library/LaunchAgents" as NSString).expandingTildeInPath
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>Label</key><string>io.github.kyrie-young-wq.mivolume</string>
                <key>ProgramArguments</key>
                <array><string>/Applications/MiVolume.app/Contents/MacOS/MiVolume</string></array>
                <key>RunAtLoad</key><true/>
                <key>KeepAlive</key><false/>
                <key>ProcessType</key><string>Interactive</string>
            </dict>
            </plist>
            """
            try? plist.write(toFile: launchAgentPath, atomically: true, encoding: .utf8)
        }
        if let item = statusItem.menu?.items.first(where: { $0.title == "开机自启动" }) {
            item.state = isLoginEnabled() ? .on : .off
        }
    }
}

// MARK: - 入口

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
