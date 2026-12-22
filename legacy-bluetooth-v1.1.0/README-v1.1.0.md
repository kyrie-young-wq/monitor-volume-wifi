# MiVolume — 用蓝牙控制 REDMI 显示器音量

Mac 音量键（F10/F11/F12）直接控制 **REDMI 显示器 G Pro 32U 2026** 的音量。
音频仍走 USB-C/DP 无损链路，音量指令走显示器蓝牙的 AVRCP 绝对音量通道。

## 为什么需要它

这台显示器在 macOS 里有两个坑：

1. **音频设备本身没有音量属性**：`Mi Monitor`（XMI，DP 通道）的 CoreAudio `kAudioDevicePropertyVolumeScalar` 是 `settable=false`，也没有 dB 范围。系统音量键对它完全无效（不是设置问题，是设备能力问题）。
2. **DDC/CI 读通道不通**：实测 `IOAVServiceWriteI2C` 返回 SUCCESS，`IOAVServiceReadI2C` 返回 `0x-1feebfff`，显示器不应答。所以 MonitorControl 这类 DDC 方案在这台机器上无效。

但显示器的蓝牙是 **A2DP sink（AVRCP + A2DP + ACL）**，Mac 连上后它的每通道音量属性是 `settable=true` —— 写这个属性会通过 AVRCP 绝对音量改显示器的主音量（实测显示器会弹音量条、喇叭音量确实变化）。

## 怎么做的

| 环节 | 实现 |
|---|---|
| 找设备 | 枚举 CoreAudio 设备，名字含 `REDMI` 且输出通道有音量属性 |
| 读/写音量 | `kAudioDevicePropertyVolumeScalar`，output scope，element 1 和 2 各写一次 |
| 接管按键 | `CGEvent.tapCreate(.cgSessionEventTap)` 拦 `systemDefined` 事件（subtype 8），keyCode 0=音量+/1=音量-/7=静音，吞掉事件 |
| 只在合适时接管 | 当前默认输出设备名含 `Mi Monitor` 才拦截，插耳机/切设备时自动放行 |
| 音量 HUD | 无边框 NSPanel，屏幕下方中央，1.4 秒淡出 |
| 蓝牙连接策略 | **按需连接**：平时保持断开（否则这台显示器一看到 A2DP 连接就把画面切到"蓝牙音乐"界面）；按音量键才连，调完 5 秒无操作自动断开 |
| 连接期间连按 | 连接建立过程中的按键累积在 `pendingValue`，连上后一次性写入，不丢按键 |
| 音量记忆 | 断开时 CoreAudio 设备不存在，音量值缓存在 UserDefaults；静音不覆盖缓存值 |
| 开机自启 | `~/Library/LaunchAgents/io.github.kyrie-young-wq.mivolume.plist`（`RunAtLoad`） |

## 文件

- 源码：`Sources/main.swift`
- 构建：`build.sh`
- 安装：`/Applications/MiVolume.app`
- 诊断日志：`/tmp/mivolume_debug.log`（记录 tap 创建、权限状态、收到的事件）

## 构建与安装

```bash
cd monitor-volume-wifi
./build.sh
rm -rf /Applications/MiVolume.app && cp -R build/MiVolume.app /Applications/
open /Applications/MiVolume.app
```

## ⚠️ 重新编译后必须重新授权辅助功能

app 是 **ad-hoc 签名**（没有开发者证书）。macOS 的 TCC 把辅助功能授权绑在 cdhash 上，
**每重新编译一次 cdhash 就变一次，旧授权立即失效**，表现为：开关在系统设置里显示"开"，
但 `AXIsProcessTrusted()` 返回 false、音量键没反应。

重新授权流程（约 30 秒）：

```bash
pkill -f '/Applications/MiVolume.app'
tccutil reset Accessibility io.github.kyrie-young-wq.mivolume     # 不需要密码
open /Applications/MiVolume.app                      # 会弹出权限请求框
```

然后在弹出的框里点「打开系统设置」→ 在「隐私与安全性 → 设备控制和数据访问」里
把 **MiVolume.app** 的开关打开（**这一步需要输入登录密码或 Touch ID**），
再回来看 `/tmp/mivolume_debug.log` 出现 `eventTap 创建成功 trusted=true` 就成了。

如果只是日常使用（不改代码），不需要做任何事。

想彻底摆脱这一步：用一张本地自签名代码签名证书签 app（`codesign --sign "<证书CN>"`），
TCC 会按证书身份而不是 cdhash 记录，重编译不再掉权限。代价是建证书要过一次 Keychain。
