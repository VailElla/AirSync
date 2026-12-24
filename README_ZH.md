[English](README.md) · **简体中文**

[![AirSync，让 Mac 和 HomePod 同时播放](docs/images/airsync.jpg)](https://github.com/VailElla/AirSync/releases/tag/v1.3.0)

# AirSync

让 **Mac 扬声器和 HomePod 一起播放**同一首歌。AirSync 常驻 macOS 菜单栏，沿用系统的 AirPlay 连接。用键盘音量键一起调节两边，也可以单独把离你更近的那一侧调轻一点。

**[下载 Mac 版](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-1.3.0-macOS-universal.zip)** · [24 秒中文演示（MP4）](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-24s-zh-CN.mp4) · [版本说明与校验文件](https://github.com/VailElla/AirSync/releases/tag/v1.3.0) · [从源码构建](#编译与安装)

[![macOS](https://img.shields.io/badge/macOS-15%2B-blue.svg)](#运行要求)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#编译与安装)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](https://github.com/the-shop/mitnc/blob/main/LICENSE)

## 第一次使用

1. 解压下载的 ZIP，将 **AirSync** 拖入“应用程序”并打开。在屏幕顶部的菜单栏找电脑和音箱图标。
2. 在 Mac 的**控制中心 → 声音**中选择自己的 HomePod。AirSync 默认会在系统切到 AirPlay 后自动启动双输出，也可以在菜单栏中选择**同步播放**。首次使用请按系统提示允许录制系统音频。
3. 选择**同步联动**，用键盘控制两边的音量。想单独调节时，切换到**独立控制**。

如果两边的鼓点听起来有先后，先暂停音乐和视频，再点**麦克风校准**。正常播放不使用麦克风。AirSync 会延迟本机声音来匹配 AirPlay，AirPlay 自身的延迟仍然存在。

> 通用安装包支持 Apple 芯片和 Intel Mac，使用临时签名，未经 Apple 公证，macOS 可能会阻止打开。也可以按下方步骤自行编译。演示片中的界面和波形为动画，当前版本的真机声学验收状态见[验证摘要](#验证摘要)。

## 核心特性

- **自动启动、耳机与三路播放（菜单栏）**
  - 默认开启“默认输出为 AirPlay 时自动启动双输出”。AirSync 启动时以及系统切到 AirPlay 时都会检查当前默认媒体输出。手动停止后，本次连接保持停止，重新选择 AirPlay 或重新启用开关后才会再次自动开始。需要开机后一直监听时，可同时开启“登录时启动”。
  - 在“同步到”选择已连接的有线、USB 或蓝牙耳机，也能在播放中切换。应用会记住所选设备，离线时等待原设备，不替换为其他扬声器。首次选择耳机采用独立音量，启动时保留设备的音量和静音。耳机须在 macOS 中提供兼容的音频输出格式，蓝牙延迟可能随工作模式变化。
  - 在 P1 模式选择耳机后，勾选“同时播放到 Mac 扬声器”可让 AirPlay、耳机、内置扬声器一起播放。内置扬声器使用独立的 HAL 延迟和音量，跟随 AirPlay 静音。麦克风校准仅用于两路扬声器，校准前请关闭第三路。P2 不提供第三路。
  - 其他 AirPlay 接收器也会触发自动启动。无法确认具体接收器时，只使用本次连接的延迟设置，不读取或覆盖指定 HomePod 的校准。

- **双输出与延迟补偿（`P1-B` / `P1-A` / `P2`）**
  - 保留 Apple 原生 HomePod 输出路径；历史 macOS 27.2 环境报告为 48 kHz 缓冲实时引擎（`128f` / `2.67 ms`）。
  - 采用 **HomePod 设备作用域 Process Tap**（`stream = 0`，排除自身进程），避免本机桥接再次播放其他输出设备上的系统提示音。
  - 非阻塞 SPSC 环形缓冲、回调级读写保护、慢速 PI 与三次 Hermite ASRC 补偿独立时钟漂移；模拟结果与真实声学结果分别验收。
  - 自动监听 macOS 27.2 动态 `kAudioStreamPropertyLatency` 变化（如 `15,600f ↔ 17,760f`）并无爆音平滑追平延迟。
- **系统音量三路控制（同步联动 + 分别控制 Mac 与 HomePod）**
  - 内置 **总音量（同步）**、**HomePod 独立音量**、**Mac 独立音量** 三路真实系统硬件滑块与静音按钮，空闲和运行期间均可实时操作。
  - 支持运行中实时切换 **同步联动 / 独立控制**：同步模式下键盘音量键与总滑块联动两侧并保留个体音量差；独立模式下双方互不干扰（利用 Process Tap pre-mute 特性，单独静音 HomePod 时 Mac 仍可继续播放）。
  - 提供一键 **对齐** 按钮快速拉平 Mac 与 HomePod 音量。
- **保持 AirPlay 连接，切换三种播放模式**
  - 连接 HomePod 后可选择 **仅 Mac / 同步播放 / 仅 HomePod**。仅 Mac 会确认 HomePod 的硬件静音，并旁路额外的同步延迟。P1-B 仍保留约 25 ms 环形缓冲及设备本身的延迟。切到仅 HomePod 会停止本机桥接，并在同一条音频路由仍有效时恢复先前的静音状态。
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

AirSync 使用 Core Audio Process Tap 桥接本机音频，无需安装虚拟声卡或更改系统完整性保护。系统继续负责 AirPlay 传输。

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

- **macOS 15.0+**（历史真机环境为 macOS 27.2 Build `26B118` / Apple M4 Pro；当前版本验证范围见下方验证摘要）
- 仅从源码构建时需要 **Xcode 16+ / Swift 6.0+**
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

[GitHub Actions](https://github.com/VailElla/AirSync/actions/workflows/ci.yml) 提供每次提交的构建和回归结果。硬件测试须按版本核对。旧版的单偏移数据无法确定有符号的到达时间误差，当前验证工具会交叉检查三个偏移。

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
