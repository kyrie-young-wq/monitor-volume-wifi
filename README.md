# MiVolume

> 用 Mac 键盘上的音量键（F11 / F12 / 静音）直接控制 **REDMI 显示器 G Pro 32U 2026** 的音量。
> 音频仍然走 USB-C / DisplayPort 数字链路，只有音量指令走局域网 HTTP。

**MiVolume** lets you control the volume of a REDMI G Pro 32U 2026 monitor with the
standard macOS volume keys over Wi-Fi. Audio stays on USB-C / DisplayPort; only volume
commands travel over your LAN.

> 非官方项目，与 Xiaomi / Redmi 无关联。REDMI、Xiaomi、HyperOS 等商标归其权利人所有。

## 特性

- 用 F11 / F12 / 静音键直接调显示器音量，有屏幕下方 HUD 反馈
- 只在你当前默认输出设备是 `Mi Monitor` 时接管音量键，插耳机/切设备自动放行
- 通过 SSDP 组播 / 网段扫描 / Bonjour 找显示器，自动记住上次 IP
- 菜单栏常驻：滑块调音量、静音、重新发现显示器、开机自启动
- 纯 Swift 单文件，无第三方依赖

## 环境要求

- macOS 13 或更新版本（在 Apple Silicon 上测试通过）
- Xcode Command Line Tools：`xcode-select --install`
- 一台与 Mac 在同一局域网内的显示器：**REDMI G Pro 32U 2026**（Xiaomi HyperOS，6095 端口）
- 已知限制：其他型号未验证；显示器需连 WiFi 并在 OSD 里配置好网络

## 安装

```bash
git clone https://github.com/kyrie-young-wq/monitor-volume-wifi.git
cd monitor-volume-wifi
./build.sh --install      # 编译 → ad-hoc 签名 → 安装到 /Applications → 启动
```

也可以手动来：

```bash
./build.sh                              # 只生成 build/MiVolume.app
ditto build/MiVolume.app /Applications/MiVolume.app
open -a /Applications/MiVolume.app
```

## 首次授权

MiVolume 通过 `CGEvent` 事件 tap 接管媒体键，需要**辅助功能**权限：

1. 启动后会弹出授权提示 → 打开 **系统设置 → 隐私与安全性 → 辅助功能**
2. 打开 **MiVolume** 的开关
3. 如没有弹窗 / 开关找不到：`tccutil reset Accessibility io.github.kyrie-young-wq.mivolume` 后重开 app

## 使用

- `F11` 音量 -3，`F12` 音量 +3，静音键 = 静音 / 恢复
- 只有默认输出设备名含 `Mi Monitor` 时才会接管；其他时候按键照常交给系统
- 菜单栏图标：拖动滑块、静音、重新发现显示器、开机自启动
- 可调参数在 `Sources/main.swift` 顶部：`kStep = 3`（每次按键级数，1–100 刻度）、`kHTTPPort = 6095`、`kAudioTargetKeyword = "Mi Monitor"`

## 工作原理

显示器在 WiFi 上跑一个 `MiTV Assistant Server/1.0`（UPnP `modelName: hyperDLNA`），6095 端口：

```text
GET http://<IP>:6095/controller?action=getvolume
→ {"status":0,"msg":"success","data":{"stream":"music","maxVolume":100,"volume":28}}

GET http://<IP>:6095/controller?action=keyevent&keycode=volumeup
GET http://<IP>:6095/controller?action=keyevent&keycode=volumedown
→ {"status":0,"msg":"success","data":{}}     # 每次 ±1 级
```

`action=setvolume`、UPnP RenderingControl 的 `SetVolume`、`keyevent&keycode=mute` 等
都试过，无效；只能走增量。协议细节见 `docs/protocol.md`。

- **设备发现**：缓存 IP → SSDP 组播 → 扫本机 /24 → Bonjour `_airkan._tcp` 兜底
- **音量模型**：本地维护 0~maxVolume；按键 ±kStep，差值排队串行发 HTTP，连按不丢
- **静音**：记住当前值 → 逐级降到 0；再按恢复
- **按键接管**：`CGEvent.tapCreate(.cgSessionEventTap)` 拦 `systemDefined`(subtype 8)
- **HUD**：无边框 NSPanel，屏幕下方中央，1.4 秒淡出
- **开机自启**：`~/Library/LaunchAgents/io.github.kyrie-young-wq.mivolume.plist`

## 已知限制

- 显示器必须和 Mac 在同一个局域网，且显示器已在 OSD 里配置 WiFi。
- 显示器是 0~100 刻度、每次 HTTP 只调 1 级（约 70–80 ms），大跨度调整要几秒。
- 用遥控器改过音量后，菜单/图标最多 10 秒内同步。
- 未经充分测试的型号/固件可能不兼容。

## 隐私

- 无遥测、无外部网络请求；只访问你局域网里显示器的 6095 端口
- 日志：`~/Library/Logs/MiVolume.log`（超过 2 MB 自动轮转为 `.old`）

## 许可

[MIT](LICENSE)
