# AirSync — Mac + HomePod 原生双扬声器同步音频

[English](README.md) | [简体中文](README_ZH.md)

[![macOS](https://img.shields.io/badge/macOS-15%2B%20%7C%2027.2%20%E5%AE%9E%E6%B5%8B%E9%AA%8C%E8%AF%81-blue.svg)](#运行要求)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#编译与安装)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

**AirSync** 是一款原生 macOS 菜单栏应用与命令行工具，可让 **Mac 内置扬声器** 与 **Apple HomePod** 同时播放并实现毫秒级声学时间对齐——同时完整保留 Apple 原生 HomePod AirPlay 音频链路、系统音量键以及断连自动回退能力。

> **100% 原生架构**：不自建第三方 AirPlay 发送端、不安装内核/HAL 虚拟声卡驱动、不关闭 SIP、不篡改 `com.apple.airplay` 系统偏好；仅使用 Apple 公开框架（`CoreAudio`、Core Audio Process Tap `CATapDescription`、`Network`、`SwiftUI`、`ServiceManagement` 与可选 `AXUIElement`）。

---

## 核心特性

- **毫秒级声学对齐双输出（`P1-B` / `P1-A` / `P2`）**
  - 完整保留 HomePod 原生 macOS 27.2 48 kHz 缓冲低延迟引擎（`128f` / `2.67 ms`），61 分钟真机实测 HomePod 额外延迟增量仅 **`+0.007 ms` P50**。
  - 采用 **HomePod 设备作用域 Process Tap**（`stream = 0`，排除自身进程），彻底消除系统提示音在 Mac 扬声器上的延迟重声。
  - 无锁 seqlock SPSC 环形缓冲 + 慢速 PI + 三次 Hermite ASRC 消除两台独立时钟漂移：61 分钟真机连续播放实测 **`0` underrun、`0` overrun、`\|res\| P50 = 0.439 ms`、`P95 = 2.569 ms`、长期漂移 `-0.076 ms/hr`**。
  - 自动监听 macOS 27.2 动态 `kAudioStreamPropertyLatency` 变化（如 `15,600f ↔ 17,760f`）并无爆音平滑追平延迟。
- **系统音量三路控制（同步联动 + 分别控制 Mac 与 HomePod）**
  - 内置 **总音量（同步）**、**HomePod 独立音量**、**Mac 独立音量** 三路真实系统硬件滑块与静音按钮，空闲和运行期间均可实时操作。
  - 支持运行中实时切换 **同步联动 / 独立控制**：同步模式下键盘音量键与总滑块联动两侧并保留个体音量差；独立模式下双方互不干扰（利用 Process Tap pre-mute 特性，单独静音 HomePod 时 Mac 仍可继续播放）。
  - 提供一键 **对齐** 按钮快速拉平 Mac 与 HomePod 音量。
- **三态无感瞬切与冷启动自动接管（并保留辅助功能一键切换）**
  - HomePod 挂载后，界面顶部提供 **仅 Mac / 双扬声器 / 仅 HomePod** 三态瞬切：**仅 Mac** 模式利用 pre-mute Process Tap 保持 HomePod 挂载静音并将本机延迟旁路至 `0 ms`（键盘音量键依然平滑控制 Mac 音量），三态切换 **毫秒级生效、零断连、零弹窗**；同时提供次级 **断开 HomePod** 按钮用于彻底释放 HomePod（如打低延迟游戏）。
  - 通过公开 `Network.framework`（Bonjour `_airplay._tcp`）自动发现局域网 HomePod。面对休眠未挂载的 HomePod，默认采用**优雅冷启动自动接管**（打开系统声音面板、零辅助功能强弹窗，用户点选一次后由 `HALMonitor` 自动接管启动），同时保留可选的 **辅助功能一键自动切换** 供进阶用户按需开启。
- **内置可选麦克风一键声学校准**
  - 按需播放约 5 秒低音量双偏移扫频，自动测算真实空间到达误差并持久化保存；正常播放期间绝不开启麦克风。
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

- **macOS 15.0+**（已在 macOS 27.2 Build `26B118` / Apple M4 Pro 真机充分验证）
- **Xcode 16+ / Swift 6.0+**
- 与 Mac 处于同一局域网的 **HomePod / HomePod mini**
- **系统权限**（均通过 macOS 标准弹窗由用户主动授权）：
  - **系统音频录制**（双输出必需）：用于本地桥接系统音频至 Mac 扬声器。
  - **本地网络**（推荐）：用于 Bonjour 发现局域网 HomePod 名称。
  - **辅助功能**（可选）：用于休眠未挂载状态下自动经控制中心 / 声音设置一键切换到 HomePod。
  - **麦克风**（可选）：仅在手动点击「麦克风校准」时短暂使用约 5 秒。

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

# 启动推荐 P1-B 双输出并执行一次性声学校准
.build/release/airsync --mode p1-ring --delay-ms auto --calibrate

# 启动 P1-A 单聚合路线
.build/release/airsync --mode p1-single --delay-ms auto

# 60 分钟加速时钟漂移 / 抖动 / 断连重连仿真
.build/release/airsync --simulate-60m --json-out /tmp/m2-sim-60m.json
```

---

## 实测验证摘要

完整调研过程、架构取舍与实测数据见 [docs/RESEARCH.md](docs/RESEARCH.md) 与 [docs/VALIDATION.md](docs/VALIDATION.md)：

| 验收指标 | 真机实测结果（`REAL_DEVICE`） |
|---|---|
| 61 分钟不间断 P1-B 连续长测（`3,660.6 s`） | **`0` underruns / `0` overruns**，`344,243` 次回调 |
| 双扬声器声学到达误差（`n = 40`，8 个采样点） | **`\|res\| P50 = 0.439 ms`**、**`P95 = 2.569 ms`**（`≤ 5 ms`）、`Max = 2.704 ms` |
| 长期时钟漂移斜率 | **`-0.076 ms/hr`**（相对未补偿 `+33.0 ms/hr` 抑制超过 `430×`） |
| HomePod 额外延迟增量 | **`+0.007 ms` P50** / **`+0.29 ms` P95** |
| 系统提示音双回声 | **彻底消除**（设备作用域 Tap 实测 `3/3` 单峰 `58.31 ms`） |

---

## 开源许可

本项目采用 [MIT License](LICENSE) 开源，`Sources/` 下所有代码均为独立编写的原生 Swift 代码。
