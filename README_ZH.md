# AirSync — Mac + HomePod 原生双扬声器同步音频

[English](README.md) | [简体中文](README_ZH.md)

[![macOS](https://img.shields.io/badge/macOS-15%2B%20%7C%2027.2%20%E5%AE%9E%E6%B5%8B%E9%AA%8C%E8%AF%81-blue.svg)](#运行要求)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#编译与安装)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](https://github.com/the-shop/mitnc/blob/main/LICENSE)

**AirSync** 是一款原生 macOS 菜单栏应用与命令行工具，可让 **Mac 内置扬声器** 与 **Apple HomePod** 同时播放并实现毫秒级声学时间对齐——同时完整保留 Apple 原生 HomePod AirPlay 音频链路、系统音量键以及断连自动回退能力。

> **100% 原生架构**：不自建第三方 AirPlay 发送端、不安装内核/HAL 虚拟声卡驱动、不关闭 SIP、不篡改 `com.apple.airplay` 系统偏好；音频引擎使用 Apple 公开框架（`CoreAudio`、Core Audio Process Tap `CATapDescription`、`Network`、`SwiftUI`、`ServiceManagement`）。

> **PR #1 验证状态**：本次设备身份、取消、校准、HAL 与 DSP 修复见[审查报告](docs/PR1_AUDIT.md)。macOS CI、模拟测试与物理 HomePod 测量分别报告。现有 `real-*.json` 属于历史版本，本次修复版的真机验收仍未执行。旧的单偏移 soak 方法不足以确定有符号对齐误差，已改为三偏移交叉验证。

---

## 核心特性

- **毫秒级声学对齐双输出（`P1-B` / `P1-A` / `P2`）**
  - 保留 Apple 原生 HomePod 输出路径；历史 macOS 27.2 环境报告为 48 kHz 缓冲实时引擎（`128f` / `2.67 ms`）。
  - 采用 **HomePod 设备作用域 Process Tap**（`stream = 0`，排除自身进程），彻底消除系统提示音在 Mac 扬声器上的延迟重声。
  - 非阻塞 SPSC 环形缓冲、回调级读写保护、慢速 PI 与三次 Hermite ASRC 补偿独立时钟漂移；模拟结果与真实声学结果分别验收。
  - 自动监听 macOS 27.2 动态 `kAudioStreamPropertyLatency` 变化（如 `15,600f ↔ 17,760f`）并无爆音平滑追平延迟。
- **系统音量三路控制（同步联动 + 分别控制 Mac 与 HomePod）**
  - 内置 **总音量（同步）**、**HomePod 独立音量**、**Mac 独立音量** 三路真实系统硬件滑块与静音按钮，空闲和运行期间均可实时操作。
  - 支持运行中实时切换 **同步联动 / 独立控制**：同步模式下键盘音量键与总滑块联动两侧并保留个体音量差；独立模式下双方互不干扰（利用 Process Tap pre-mute 特性，单独静音 HomePod 时 Mac 仍可继续播放）。
  - 提供一键 **对齐** 按钮快速拉平 Mac 与 HomePod 音量。
- **保持 AirPlay 连接，切换三种播放模式**
  - 连接 HomePod 后可选择 **仅 Mac / 双扬声器 / 仅 HomePod**。仅 Mac 会确认 HomePod 的硬件静音，并旁路额外的同步延迟。P1-B 仍保留约 25 ms 环形缓冲及设备本身的延迟。切到仅 HomePod 会停止本机桥接，并在同一条音频路由仍有效时恢复先前的静音状态。
  - 系统已经连接 AirPlay 时，点击“开始双输出”即可接入。AirSync 可选地只读查询 AVFoundation 未公开的系统音频路由接口，核对 Bonjour 的物理设备 ID。若系统未提供身份、HAL 仅显示 AirPlay，则从 HAL 自动延迟开始，本次微调和麦克风校准仅对本次连接生效，单独保留已知 HomePod 的专属配置。
  - **断开 HomePod** 将系统输出切回所选本机扬声器。
- **内置可选麦克风一键声学校准**
  - 校准前请暂停音乐和视频。AirSync 会在打开麦克风前检查当前输出是否还在播放声音。若 Mac 或 HomePod 的已知音量低于 10%，会提示应调高哪一端。测量期间也会检查测试音间隙是否出现其他声音，以及输出信号是否超过一次测试音的时长。若麦克风连续几次收到的测试音太弱，会提示稍微调高较小声的一端或移近麦克风。测量失败时保留原有延迟。
  - 点击校准后，程序确认 +75、+125、+170 毫秒三个测试延迟依次生效，每组播放两次低音量测试音。缺少有效测量或重复结果不一致时，该组最多补测一次。遇到随偏移一同移动的多条到达路径时，若当前输出支持，会额外反转两台扬声器的到达顺序，重复测量以分辨直达声。各组测量共同确认延迟后才应用结果，测量结束即关闭麦克风。校准与手动 trim 按物理 HomePod、双方 UID、模式与音频格式保存，有效期 30 天，断线、睡眠及格式变化会使其失效；不沿用身份未知的旧全局配置。
  - 菜单栏诊断日志按本机日期追加到 `~/Library/Logs/AirSync/AirSync-YYYY-MM-DD.log`，菜单与文件都使用本机时间并标注时区。校准日志保存播放状态、采样数量和到达时间差；麦克风采样只在内存中处理。
  - **Auto HAL** 重新读取当前输出的时序。在新同步延迟可用时，重置声学校准与手动微调。
- **自动识别系统语言（多语言支持）**
  - 默认自动跟随 macOS 系统语言，完整支持 **English**、**简体中文**、**繁體中文**、**日本語**、**한국어**（含系统 TCC 权限弹窗多语言 `.lproj/InfoPlist.strings`），并可在菜单栏右上角随时切换。

---

## 架构概览

```text
                        macOS 系统音频
                                │
                 ┌──────────────┴──────────────┐
                 │（保留原样为系统默认输出）    │（HomePod 设备作用域 Tap，
                 ▼                              │  stream=0，排除自身 PID）
      Apple 原生 HomePod 链路                  ▼
  （48 kHz / 128f，macOS 27.2        AirSync 本机桥接（P1）
    缓冲实时引擎）                    ├─ P1-B（推荐）：Tap 聚合 -> 无锁 SPSC 环
                 │                   │     + Seqlock 时间戳 + 慢速 PI + 三次 ASRC
                 │                   │     + 分数延迟线 + 平滑增益
                 │                   └─ P1-A：单聚合（HAL 漂移补偿）
                 │                         + 分数延迟线 + 平滑增益
                 ▼                             ▼
              HomePod                 MacBook Pro 扬声器
                 └──────── 声学时间对齐 ────────┘
```

若本机输出链路慢于 HomePod（`L_local > L_homepod`），可切换至兜底路线 **P2（静音分流）** 对 HomePod 侧施加补偿延迟。

---

## 运行要求

- **macOS 15.0+**（历史真机环境为 macOS 27.2 Build `26B118` / Apple M4 Pro；当前版本验证范围见上方说明）
- **Xcode 16+ / Swift 6.0+**
- 与 Mac 处于同一局域网的 **HomePod / HomePod mini**
- **系统权限**（均通过 macOS 标准弹窗由用户主动授权）：
  - **系统音频录制**（双输出必需）：用于本地桥接系统音频至 Mac 扬声器。
  - **本地网络**：用于通过 Bonjour `_airplay._tcp` 发现 HomePod 身份。
  - CLI 在通用 AirPlay 输出上需要你先核实控制中心显示的接收器，然后显式传入 `--confirm-current-homepod`。
  - **麦克风**（可选）：仅在明确启动「麦克风校准」或声学测试命令时使用；权限弹窗可能延长校准时间。

---

## 编译与安装

```bash
# 1. 克隆仓库
git clone https://github.com/VailElla/AirSync.git
cd AirSync

# 2. 编译全部目标并运行单元测试（Release）
swift build -c release
swift test -c release

# 3. 打包并安装到 /Applications/AirSync.app（建议传 --sign "<你的 Apple Development 证书>" 以稳定保留系统权限）
./tools/build-app-bundle.sh --install
open /Applications/AirSync.app
```

---

## 命令行用法

```bash
# 查看 CoreAudio HAL 设备与进程状态（只读）
.build/release/route-probe --outputs-only --processes

# 列出物理 HomePod ID，再明确选择目标（替换下方示例 ID）
.build/release/airsync --list-homepods
export AIRSYNC_HOMEPOD_ID="AA:BB:CC:DD:EE:FF"

# 启动推荐 P1-B 双输出并执行一次性声学校准
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --delay-ms auto --calibrate

# 启动 P1-A 单聚合路线
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-single --delay-ms auto

# 60 分钟加速时钟漂移 / 抖动 / 断连重连仿真
.build/release/airsync --simulate-60m --json-out /tmp/m2-sim-60m.json

# 三偏移声学交叉验证，运行期间持续记录原始遥测
caffeinate -i python3 tools/soak-driver.py --homepod-device-id "$AIRSYNC_HOMEPOD_ID" \
    --mode p1-ring --duration-sec 3660 --probe-interval-sec 600 --calibrate \
    --out-json /tmp/airsync-current-soak.json --telemetry-jsonl /tmp/airsync-current-soak.jsonl
```

---

## 验证摘要

当前版本的证据与复现步骤见 [docs/PR1_AUDIT.md](docs/PR1_AUDIT.md)。历史测量与架构调研保留在 [docs/VALIDATION.md](docs/VALIDATION.md) 和 [docs/RESEARCH.md](docs/RESEARCH.md)。

| 证据分类 | 适用范围 |
|---|---|
| `MACOS_CI` | Release 构建/测试、Thread Sanitizer、应用签名、交错模拟性能比较；以审查报告中的提交和 Actions 运行记录为准。 |
| `SIMULATED` | 路由身份/取消模型、生命周期、并发 DSP、漂移/抖动模拟，以及验证工具的失败检测。 |
| `REAL_DEVICE` | 仅已有历史记录；本次版本的路由、声学同步、CPU/RSS、物理重连及睡眠唤醒均为 `NOT_VERIFIED`。 |

soak 工具现在要求连续且新鲜的遥测、持续递增的输入/输出回调、完整试次、实际生效的 80/120/160 ms 探测偏移、以及三个偏移下相互一致的有符号误差。每次收音保留最多六个间隔至少 5 ms 的峰。如果多条声路都能解释测量，工具按路由可用延迟最多反向调整 80 ms，核对实际生效值，并把复核试次纳入误差统计。仍有歧义时验收失败。证据缺失或验收失败返回非零状态；历史单偏移摘要不能替代本次验收。

---

## 许可

本项目按 [MITNC-1.0 许可证](LICENSE) 发布，`Sources/` 下所有代码均为独立编写的原生 Swift 代码。
