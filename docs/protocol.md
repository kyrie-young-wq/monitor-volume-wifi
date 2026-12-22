# MiVolume 协议笔记

MiVolume 通过局域网 HTTP 与显示器通信。显示器是 Xiaomi HyperOS 设备（UPnP
`modelName: hyperDLNA`、`modelURL: hyperos.mi.com/continuity`），在 WiFi 上开了
`MiTV Assistant Server/1.0`，端口 6095。

## 可用接口

```text
GET http://<显示器IP>:6095/controller?action=getvolume
→ {"status":0,"msg":"success","data":{"stream":"music","maxVolume":100,"volume":28}}

GET http://<显示器IP>:6095/controller?action=keyevent&keycode=volumeup
GET http://<显示器IP>:6095/controller?action=keyevent&keycode=volumedown
→ {"status":0,"msg":"success","data":{}}     # 每次 ±1 级
```

## 探测过但无效的

- `action=setvolume`
- UPnP RenderingControl 的 `SetVolume`（返回 200 但不生效）
- `keyevent&keycode=mute`
- 数字 keycode（164 等返回 404）

所以只能走 `keyevent` 增量调整。

## 其他端口

- 49152：UPnP MediaRenderer
- 47000：AirTunes（AirPlay 音频接收）
- 投屏服务 `_airkan._tcp`：6088

## 发现与延迟

- 设备发现：缓存 IP → SSDP 组播 → 扫本机 /24 网段找 6095 → Bonjour `_airkan._tcp` 兜底
- 显示器固件每次 `keyevent` 约 70–80 ms，且不支持批量；并发请求会被服务端严格串行处理。
- 当前 `kStep = 3`（约 230 ms/次），可在 `Sources/main.swift` 顶部调整。
