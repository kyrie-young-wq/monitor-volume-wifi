import Cocoa
import CoreAudio
import IOBluetooth
import ApplicationServices
import ServiceManagement

// ============================================================
// MiVolume — 用蓝牙 AVRCP 控制 REDMI 显示器音量
// 音频仍走 USB-C/DP（无损），音量指令走显示器蓝牙通道
// ============================================================

let kStep: Float = 1.0 / 16.0
let kMonitorKeyword = "REDMI"        // 显示器蓝牙音频设备名关键字
let kAudioTargetKeyword = "Mi Monitor" // 真正出声的音频设备名关键字

// MARK: - 诊断日志（写入 /tmp/mivolume_debug.log）
func dbg(_ msg: String) {
    let line = "\(Date()): \(msg)\n"
    let path = "/tmp/mivolume_debug.log"
    if let h = FileHandle(forWritingAtPath: path) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile()
    } else {
        try? line.write(toFile: path, atomically: true, encoding: .utf8)
    }
}

// MARK: - CoreAudio helpers

func propAddr(_ sel: AudioObjectPropertySelector,
              _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
              _ el: UInt32 = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: el)
}

func deviceName(_ id: AudioDeviceID) -> String {
    var a = propAddr(kAudioObjectPropertyName)
    var s = UInt32(MemoryLayout<CFString?>.size)
    var n: CFString?
    let e = withUnsafeMutablePointer(to: &n) { AudioObjectGetPropertyData(id, &a, 0, nil, &s, $0) }
    return e == noErr ? ((n as String?) ?? "") : ""
}

func allDevices() -> [AudioDeviceID] {
    var a = propAddr(kAudioHardwarePropertyDevices)
    var s: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s) == noErr else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(s) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s, &ids) == noErr else { return [] }
    return ids
}

func defaultOutputDevice() -> AudioDeviceID {
    var a = propAddr(kAudioHardwarePropertyDefaultOutputDevice)
    var d = AudioDeviceID(0)
    var s = UInt32(MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &s, &d)
    return d
}

func outputChannelCount(_ id: AudioDeviceID) -> Int {
    var a = propAddr(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput)
    var s: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &s) == noErr, s > 0 else { return 0 }
    let buf = UnsafeMutableRawPointer.allocate(byteCount: Int(s), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { buf.deallocate() }
    let p = buf.bindMemory(to: AudioBufferList.self, capacity: 1)
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, p) == noErr else { return 0 }
    var total = 0
    for b in UnsafeMutableAudioBufferListPointer(p) { total += Int(b.mNumberChannels) }
    return total
}

func getChannelVolume(_ id: AudioDeviceID, _ ch: UInt32) -> Float? {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                       mScope: kAudioObjectPropertyScopeOutput, mElement: ch)
    guard AudioObjectHasProperty(id, &a) else { return nil }
    var v: Float32 = 0
    var s = UInt32(MemoryLayout<Float32>.size)
    return AudioObjectGetPropertyData(id, &a, 0, nil, &s, &v) == noErr ? v : nil
}

@discardableResult
func setChannelVolume(_ id: AudioDeviceID, _ ch: UInt32, _ value: Float32) -> Bool {
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                       mScope: kAudioObjectPropertyScopeOutput, mElement: ch)
    guard AudioObjectHasProperty(id, &a) else { return false }
    var v = max(0, min(1, value))
    return AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr
}

// MARK: - 蓝牙音量后端（按需连接：平时断开，调音量时才连，用完自动断）

final class MonitorVolumeBackend {
    enum LinkState { case idle, connecting, active }

    private(set) var btDeviceID: AudioDeviceID = 0
    private(set) var state: LinkState = .idle
    private var btDevice: IOBluetoothDevice?
    private var autoConnected = false
    private var pendingValue: Float?
    private var idleTimer: Timer?
    private var listenerInstalled = false
    /// 调完音量后保持连接的秒数（这段时间内连续按键可以立刻响应）
    private let keepAlive: TimeInterval = 5.0

    /// 缓存的音量（蓝牙断开时 CoreAudio 设备不存在，只能靠缓存做增量）
    private(set) var cachedVolume: Float

    var onStateChange: (() -> Void)?

    init() {
        let saved = UserDefaults.standard.object(forKey: "cachedVolume") as? Double
        cachedVolume = Float(saved ?? 0.5)
        _ = findPairedDevice()
        // 如果用户自己手动连了蓝牙（比如要用蓝牙听歌），我们不动它
        if btDevice?.isConnected() == true, findBTDevice() {
            state = .active
            autoConnected = false
            if let v = readVolume() { cachedVolume = v }
        }
    }

    // MARK: 设备查找

    @discardableResult
    private func findPairedDevice() -> IOBluetoothDevice? {
        guard let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return nil }
        btDevice = devices.first { ($0.name ?? "").contains(kMonitorKeyword) }
        return btDevice
    }

    /// CoreAudio 侧的显示器蓝牙音频设备（只有连接时存在）
    @discardableResult
    func findBTDevice() -> Bool {
        for d in allDevices() {
            let n = deviceName(d)
            if n.contains(kMonitorKeyword), outputChannelCount(d) > 0, getChannelVolume(d, 1) != nil {
                btDeviceID = d
                return true
            }
        }
        btDeviceID = 0
        return false
    }

    func readVolume() -> Float? {
        guard btDeviceID != 0 else { return nil }
        if let v = getChannelVolume(btDeviceID, 1) { return v }
        if let v = getChannelVolume(btDeviceID, kAudioObjectPropertyElementMain) { return v }
        return nil
    }

    private func writeVolume(_ value: Float) {
        guard btDeviceID != 0 else { return }
        let v = max(0, min(1, value))
        let chans = max(2, outputChannelCount(btDeviceID))
        var ok = false
        for c in 1...UInt32(chans) {
            if setChannelVolume(btDeviceID, c, v) { ok = true }
        }
        if !ok { _ = setChannelVolume(btDeviceID, kAudioObjectPropertyElementMain, v) }
    }

    /// 系统默认输出是否确实是这台显示器（决定要不要接管音量键）
    func isDisplayAudioActive() -> Bool {
        let n = deviceName(defaultOutputDevice())
        return n.contains(kAudioTargetKeyword) || n.contains(kMonitorKeyword)
    }

    // MARK: 主入口：设定音量

    func applyVolume(_ value: Float, persistCache: Bool = true) {
        let v = max(0, min(1, value))
        if persistCache {
            cachedVolume = v
            UserDefaults.standard.set(Double(v), forKey: "cachedVolume")
        }

        switch state {
        case .active:
            writeVolume(v)
            scheduleDisconnect()
        case .connecting:
            pendingValue = v
        case .idle:
            pendingValue = v
            connect()
        }
    }

    /// 静音：写 0 但保留 cachedVolume 作为恢复值
    func setMuted(_ muted: Bool, restoreTo: Float) {
        if muted {
            applyVolume(0)
        } else {
            applyVolume(restoreTo)
        }
    }

    // MARK: 按需连接

    private func connect() {
        guard state == .idle else { return }
        state = .connecting
        onStateChange?()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let dev = self.findPairedDevice()
            if let d = dev, !d.isConnected() {
                d.openConnection()
                self.autoConnected = true
            }
            // 等蓝牙连上 + CoreAudio 设备出现（最多 ~4 秒）
            var ok = false
            for _ in 0..<40 {
                usleep(100_000)
                if (dev?.isConnected() ?? false), self.findBTDevice() { ok = true; break }
            }

            DispatchQueue.main.async {
                if ok {
                    self.state = .active
                    if let p = self.pendingValue {
                        self.writeVolume(p)
                    } else if let real = self.readVolume() {
                        self.cachedVolume = real
                    }
                    self.pendingValue = nil
                    self.scheduleDisconnect()
                    self.onStateChange?()
                } else {
                    self.state = .idle
                    self.pendingValue = nil
                    self.onStateChange?()
                }
            }
        }
    }

    /// 调完音量后延迟断开，让 AVRCP 命令先送出去
    private func scheduleDisconnect() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: keepAlive, repeats: false) { [weak self] _ in
            self?.disconnectNow()
        }
    }

    func disconnectNow() {
        idleTimer?.invalidate()
        idleTimer = nil
        guard state == .active else { return }
        state = .idle
        onStateChange?()

        guard autoConnected else {
            // 用户自己连的蓝牙，不去断它
            return
        }
        DispatchQueue.global().async { [weak self] in
            // 给 AVRCP 音量命令 0.4 秒送达时间
            usleep(400_000)
            self?.btDevice?.closeConnection()
            self?.autoConnected = false
            DispatchQueue.main.async {
                self?.btDeviceID = 0
                self?.onStateChange?()
            }
        }
    }

    /// 强制连接（菜单里手动用）
    func connectNow(completion: @escaping (Bool) -> Void) {
        if state == .active { completion(true); return }
        pendingValue = nil
        connect()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) { [weak self] in
            completion(self?.state == .active)
        }
    }

    func startWatchingDeviceChanges(_ handler: @escaping () -> Void) {
        guard !listenerInstalled else { return }
        listenerInstalled = true
        var a = propAddr(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, DispatchQueue.main) { _, _ in
            if self.state == .active { _ = self.findBTDevice() }
            handler()
        }
    }
}

// MARK: - 音量 HUD

final class VolumeHUD {
    private var panel: NSPanel?
    private var hideTimer: Timer?

    func show(volume: Float, muted: Bool, available: Bool) {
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
    private var volume: Float = 0
    private var muted = false
    private var available = true

    func update(volume: Float, muted: Bool, available: Bool) {
        self.volume = volume
        self.muted = muted
        self.available = available
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 18, yRadius: 18)
        NSColor.black.withAlphaComponent(0.78).setFill()
        bg.fill()

        // 图标
        let iconName: String
        if !available { iconName = "exclamationmark.triangle.fill" }
        else if muted || volume <= 0.001 { iconName = "speaker.slash.fill" }
        else if volume < 0.34 { iconName = "speaker.wave.1.fill" }
        else if volume < 0.67 { iconName = "speaker.wave.2.fill" }
        else { iconName = "speaker.wave.3.fill" }
        if let img = NSImage(systemSymbolName: iconName, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 22, weight: .medium)
            let sized = img.withSymbolConfiguration(cfg) ?? img
            sized.isTemplate = true
            NSColor.white.set()
            sized.draw(in: NSRect(x: 20, y: 50, width: 26, height: 24))
        }

        // 文字
        let text: String
        if !available { text = "显示器蓝牙未连接" }
        else if muted { text = "静音" }
        else { text = "\(Int((volume * 100).rounded()))%" }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        (text as NSString).draw(at: NSPoint(x: 58, y: 54), withAttributes: attrs)

        // 进度条
        let barRect = NSRect(x: 20, y: 22, width: bounds.width - 40, height: 8)
        NSColor.white.withAlphaComponent(0.22).setFill()
        NSBezierPath(roundedRect: barRect, xRadius: 4, yRadius: 4).fill()
        let frac = muted ? 0 : CGFloat(max(0, min(1, volume)))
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
    private let backend = MonitorVolumeBackend()
    private let hud = VolumeHUD()
    private var eventTap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var muted = false
    private var lastVolume: Float = 0.5
    private var slider: NSSlider?
    private var percentLabel: NSTextField?
    private var permissionTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        // 单实例：已有同 bundle id 的实例在跑就退出
        if let bid = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                .filter { $0.processIdentifier != getpid() }
            if !others.isEmpty {
                NSLog("[MiVolume] 已有实例在运行 (pid \(others[0].processIdentifier))，本实例退出")
                NSApp.terminate(nil)
                return
            }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = icon(for: currentVolume(), muted: muted)
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.toolTip = "REDMI 显示器音量（蓝牙 AVRCP）"
        buildMenu()

        lastVolume = currentVolume()
        backend.startWatchingDeviceChanges { [weak self] in
            DispatchQueue.main.async {
                self?.refreshUI()
                if let b = self?.statusItem.button {
                    b.image = self?.icon(for: self?.currentVolume() ?? 0, muted: self?.muted ?? false)
                }
            }
        }

        // 按需连接模式：启动时不动蓝牙（避免显示器切到蓝牙音乐界面）
        backend.onStateChange = { [weak self] in
            DispatchQueue.main.async {
                self?.refreshUI()
                self?.updateHeader()
            }
        }

        installEventTap()
        refreshUI()
        startPermissionWatch()
    }

    // ---- 辅助功能权限 ----

    private func checkAccessibility(prompt: Bool) -> Bool {
        if AXIsProcessTrusted() { return true }
        if prompt {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        return false
    }

    /// 未授权时每 3 秒检查一次；授权后自动重建事件拦截，不需要用户重启 app
    private func startPermissionWatch() {
        guard !AXIsProcessTrusted() else { return }
        _ = checkAccessibility(prompt: true)
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            dbg("权限轮询: trusted=\(AXIsProcessTrusted())")
            if AXIsProcessTrusted() {
                t.invalidate()
                self.permissionTimer = nil
                self.installEventTap()
                NSLog("[MiVolume] 已获得辅助功能权限，事件拦截已重建")
            }
        }
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        _ = checkAccessibility(prompt: true)
    }

    // ---- 音量 ----

    private func currentVolume() -> Float {
        return backend.cachedVolume
    }

    private func statusSuffix() -> String {
        switch backend.state {
        case .idle: return ""
        case .connecting: return "（连接中…）"
        case .active: return "（已连接）"
        }
    }

    private func icon(for volume: Float, muted: Bool) -> NSImage? {
        let name: String
        if muted || volume <= 0.001 { name = "speaker.slash.fill" }
        else if volume < 0.34 { name = "speaker.wave.1.fill" }
        else if volume < 0.67 { name = "speaker.wave.2.fill" }
        else { name = "speaker.wave.3.fill" }
        return NSImage(systemSymbolName: name, accessibilityDescription: "显示器音量")
    }

    private func applyVolume(_ v: Float, showHUD: Bool = true) {
        let clamped = max(0, min(1, v))
        backend.applyVolume(clamped)   // 内部按需拉起蓝牙连接
        if clamped > 0 { muted = false; lastVolume = clamped }
        statusItem.button?.image = icon(for: clamped, muted: muted)
        statusItem.button?.image?.isTemplate = true
        slider?.doubleValue = Double(clamped)
        percentLabel?.stringValue = "\(Int((clamped * 100).rounded()))%"
        if showHUD { hud.show(volume: clamped, muted: muted, available: true) }
    }

    private func step(_ delta: Float) {
        let base = muted ? lastVolume : backend.cachedVolume
        if muted { muted = false }
        applyVolume(base + delta)
    }

    private func toggleMute() {
        if muted {
            muted = false
            applyVolume(lastVolume)
        } else {
            lastVolume = backend.cachedVolume
            muted = true
            backend.applyVolume(0, persistCache: false)   // 静音不改写记住的音量
            statusItem.button?.image = icon(for: 0, muted: true)
            statusItem.button?.image?.isTemplate = true
            hud.show(volume: 0, muted: true, available: true)
            slider?.doubleValue = 0
            percentLabel?.stringValue = "静音"
        }
    }

    // ---- 菜单 ----

    private func buildMenu() {
        let menu = NSMenu()

        let header = NSMenuItem(title: "REDMI 显示器音量", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let pct = NSMenuItem()
        let pctView = NSTextField(labelWithString: "\(Int((currentVolume() * 100).rounded()))%")
        pctView.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        pctView.alignment = .center
        pctView.frame = NSRect(x: 0, y: 0, width: 240, height: 20)
        pct.view = pctView
        percentLabel = pctView
        menu.addItem(pct)

        let sliderItem = NSMenuItem()
        let s = NSSlider(value: Double(currentVolume()), minValue: 0, maxValue: 1, target: self, action: #selector(sliderChanged(_:)))
        s.isContinuous = true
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

        let linkItem = NSMenuItem(title: "现在连接蓝牙", action: #selector(menuToggleLink), keyEquivalent: "r")
        linkItem.target = self
        menu.addItem(linkItem)

        let permItem = NSMenuItem(title: "授予辅助功能权限…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        permItem.target = self
        if !AXIsProcessTrusted() { menu.addItem(permItem) }

        menu.addItem(.separator())

        let loginItem = NSMenuItem(title: "开机自启动", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = isLoginEnabled() ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        menu.delegate = self
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshUI()
        updateHeader()
    }

    private func updateHeader() {
        guard let menu = statusItem.menu else { return }
        if let header = menu.items.first, header.action == nil {
            header.title = "REDMI 显示器音量" + statusSuffix()
        }
        if let link = menu.items.first(where: { $0.action == #selector(menuToggleLink) }) {
            link.title = backend.state == .active ? "断开蓝牙" : "现在连接蓝牙"
        }
    }

    private func refreshUI() {
        let v = currentVolume()
        slider?.doubleValue = Double(v)
        percentLabel?.stringValue = muted ? "静音" : "\(Int((v * 100).rounded()))%"
        statusItem.button?.image = icon(for: v, muted: muted)
        statusItem.button?.image?.isTemplate = true
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        muted = false
        applyVolume(Float(sender.doubleValue))
    }

    @objc private func menuMute() { toggleMute() }

    @objc private func menuToggleLink() {
        if backend.state == .active {
            backend.disconnectNow()
            return
        }
        backend.connectNow { ok in
            self.hud.show(volume: self.currentVolume(), muted: self.muted, available: ok)
            self.refreshUI()
            self.updateHeader()
        }
    }

    // ---- 事件拦截 ----

    private func installEventTap() {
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
            NSLog("[MiVolume] 事件拦截创建失败（需要辅助功能权限）")
            return
        }
        dbg("eventTap 创建成功 trusted=\(AXIsProcessTrusted())")
        eventTap = tap
        tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type.rawValue == NSEvent.EventType.systemDefined.rawValue else {
            return Unmanaged.passUnretained(event)
        }
        guard let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }
        dbg("收到 systemDefined data1=\(ns.data1)")
        let data1 = ns.data1
        let keyCode = (data1 & 0xffff0000) >> 16
        let flags = data1 & 0x0000ffff
        let isDown = ((flags & 0xff00) >> 8) == 0x0a
        guard isDown else { return nil }   // 只处理按下，吞掉抬起

        // 只在当前输出确实是这台显示器时才接管
        guard backend.isDisplayAudioActive() else {
            return Unmanaged.passUnretained(event)
        }

        switch keyCode {
        case 0:  // 音量+
            DispatchQueue.main.async { self.step(kStep) }
            return nil
        case 1:  // 音量-
            DispatchQueue.main.async { self.step(-kStep) }
            return nil
        case 7:  // 静音
            DispatchQueue.main.async { self.toggleMute() }
            return nil
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    // ---- 登录项 ----

    private var launchAgentPath: String {
        let dir = ("~/Library/LaunchAgents" as NSString).expandingTildeInPath
        return (dir as NSString).appendingPathComponent("io.github.kyrie-young-wq.mivolume.plist")
    }

    private var launchAgentContents: String {
        """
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
    }

    private func isLoginEnabled() -> Bool {
        FileManager.default.fileExists(atPath: launchAgentPath)
    }

    @objc private func toggleLogin() {
        // 只增删 LaunchAgent 文件（下次登录生效），不 bootstrap/bootout：
        // bootstrap 会立刻拉起第二个实例，bootout 会把当前实例杀掉。
        if isLoginEnabled() {
            try? FileManager.default.removeItem(atPath: launchAgentPath)
        } else {
            let dir = ("~/Library/LaunchAgents" as NSString).expandingTildeInPath
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? launchAgentContents.write(toFile: launchAgentPath, atomically: true, encoding: .utf8)
        }
        if let item = statusItem.menu?.items.first(where: { $0.title == "开机自启动" }) {
            item.state = isLoginEnabled() ? .on : .off
        }
    }

    @discardableResult
    private func run(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus } catch { return -1 }
    }
}

// MARK: - 入口

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
