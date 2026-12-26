<p align="center">
  <a href="./README.md">English</a> &nbsp;·&nbsp; <a href="./README.zh-CN.md">简体中文</a> &nbsp;·&nbsp; <strong>繁體中文</strong> &nbsp;·&nbsp; <a href="./README.ja.md">日本語</a> &nbsp;·&nbsp; <a href="./README.ko.md">한국어</a><br>
  <a href="./README.es.md">Español</a> &nbsp;·&nbsp; <a href="./README.fr.md">Français</a> &nbsp;·&nbsp; <a href="./README.de.md">Deutsch</a> &nbsp;·&nbsp; <a href="./README.ru.md">Русский</a> &nbsp;·&nbsp; <a href="./README.pt-BR.md">Português</a>
</p>

[![AirSync，讓 Mac 和 HomePod 同時播放](docs/images/airsync.jpg)](https://github.com/VailElla/AirSync/releases/tag/v1.3.0)

# AirSync

讓 **Mac 揚聲器和 HomePod 一起播放**同一首歌。AirSync 常駐 macOS 選單欄，沿用系統的 AirPlay 連線。用鍵盤音量鍵一起調節兩邊，也可以單獨把離你更近的那一側調輕一點。

**[下載 Mac 版](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-1.3.0-macOS-universal.zip)** · [24 秒中文演示（MP4）](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-24s-zh-CN.mp4) · [版本說明與校驗檔案](https://github.com/VailElla/AirSync/releases/tag/v1.3.0) · [從原始碼構建](#編譯與安裝)

[![macOS](https://img.shields.io/badge/macOS-15%2B-blue.svg)](#執行要求)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#編譯與安裝)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

## 第一次使用

1. 解壓下載的 ZIP，將 **AirSync** 拖入“應用程式”並開啟。在螢幕頂部的選單欄找電腦和音箱圖示。
2. 在 Mac 的**控制中心 → 聲音**中選擇自己的 HomePod。AirSync 預設會在系統切到 AirPlay 後自動啟動雙輸出，也可以在選單欄中選擇**同步播放**。首次使用請按系統提示允許錄製系統音訊。
3. 選擇**同步聯動**，用鍵盤控制兩邊的音量。想單獨調節時，切換到**獨立控制**。

如果兩邊的鼓點聽起來有先後，先暫停音樂和影片，再點**麥克風校準**。正常播放不使用麥克風。AirSync 會延遲本機聲音來匹配 AirPlay，AirPlay 自身的延遲仍然存在。

> 通用安裝包支援 Apple 晶片和 Intel Mac，使用臨時簽名，未經 Apple 公證，macOS 可能會阻止開啟。也可以按下方步驟自行編譯。演示片中的介面和波形為動畫，當前版本的真機聲學驗收狀態見[驗證摘要](#驗證摘要)。

## 核心特性

- **自動啟動與多裝置同步（選單欄）**
  - 預設開啟“預設輸出為 AirPlay 時自動開啟多裝置同步”。AirSync 啟動時以及系統切到 AirPlay 時都會檢查當前預設媒體輸出。手動停止後，本次連線保持停止，重新選擇 AirPlay 或重新啟用開關後才會再次自動開始。需要開機後一直監聽時，可同時開啟“登入時啟動”。
  - 在“同步到”中分別勾選內建揚聲器、有線耳機、USB 或藍芽等相容輸出。全部取消時僅保留 AirPlay。應用按裝置 UID 記住選擇，斷開的裝置仍可取消勾選。藍芽延遲可能隨工作模式變化。
  - 兩種 P1 模式均支援多選。每臺播放裝置都有獨立的音量和延遲滑塊。延遲可按 0.5 毫秒微調。“自動”只重新計算這臺裝置的延遲，並清除它的微調和校準記錄。使用麥克風校準或 P2 時只選一臺本地裝置。
  - “同步到”右側的篩選選單可顯示虛擬和聚合裝置。已勾選的裝置始終可見。將指標移到標題上可讀說明，展開“診斷資訊”可切換同步路線、檢視實時引數和日誌。
  - 其他 AirPlay 接收器也會觸發自動啟動。無法確認具體接收器時，只使用本次連線的延遲設定，不讀取或覆蓋指定 HomePod 的校準。

- **雙輸出與延遲補償（`P1-B` / `P1-A` / `P2`）**
  - 保留 Apple 原生 HomePod 輸出路徑；歷史 macOS 27.2 環境報告為 48 kHz 緩衝實時引擎（`128f` / `2.67 ms`）。
  - 採用 **HomePod 裝置作用域 Process Tap**（`stream = 0`，排除自身程序），避免本機橋接再次播放其他輸出裝置上的系統提示音。
  - 非阻塞 SPSC 環形緩衝、回撥級讀防寫、慢速 PI 與三次 Hermite ASRC 補償獨立時鐘漂移；模擬結果與真實聲學結果分別驗收。
  - 自動監聽 macOS 27.2 動態 `kAudioStreamPropertyLatency` 變化（如 `15,600f ↔ 17,760f`）並無爆音平滑追平延遲。
- **系統音量**
  - 同步播放時，“總音量”和總靜音控制 AirPlay 與所有正在同步的本地裝置。各裝置仍可單獨調節。“對齊”將可調節的裝置音量設為與 AirPlay 一致。
  - “同步聯動”讓系統音量鍵調節所有正在同步的裝置，保留裝置間的音量差。“獨立控制”下音量鍵只調節預設輸出。
- **保持 AirPlay 連線，切換三種播放模式**
  - 連線 HomePod 後可選擇 **僅 Mac / 同步播放 / 僅 HomePod**。僅 Mac 會確認 HomePod 的硬體靜音，並旁路額外的同步延遲。P1-B 仍保留約 25 ms 環形緩衝及裝置本身的延遲。切到僅 HomePod 會停止本機橋接，並在同一條音訊路由仍有效時恢復先前的靜音狀態。
  - 系統已經連線 AirPlay 時，點選“開始多裝置同步”即可接入。AirSync 可選地只讀查詢 AVFoundation 未公開的系統音訊路由介面，核對 Bonjour 的物理裝置 ID。若系統未提供身份、HAL 僅顯示 AirPlay，則從 HAL 自動延遲開始，本次微調和麥克風校準僅對本次連線生效，單獨保留已知 HomePod 的專屬配置。
  - **斷開 HomePod** 將系統輸出切回所選本機揚聲器。
- **內建可選麥克風一鍵聲學校準**
  - 校準前請暫停音樂和影片。AirSync 會在開啟麥克風前檢查當前輸出是否還在播放聲音。若 Mac 或 HomePod 的已知音量低於 10%，會提示應調高哪一端。測量期間也會檢查測試音間隙是否出現其他聲音，以及輸出訊號是否超過一次測試音的時長。若麥克風連續幾次收到的測試音太弱，會提示稍微調高較小聲的一端或移近麥克風。測量失敗時保留原有延遲。
  - 點選校準後，程式確認 +75、+125、+170 毫秒三個測試延遲依次生效，每組播放兩次低音量測試音。缺少有效測量或重複結果不一致時，該組最多補測一次。遇到隨偏移一同移動的多條到達路徑時，若當前輸出支援，會額外反轉兩臺揚聲器的到達順序，重複測量以分辨直達聲。各組測量共同確認延遲後才應用結果，測量結束即關閉麥克風。校準與手動 trim 按物理 HomePod、雙方 UID、模式與音訊格式儲存，有效期 30 天，斷線、睡眠及格式變化會使其失效；不沿用身份未知的舊全域性配置。
  - 選單欄診斷日誌按本機日期追加到 `~/Library/Logs/AirSync/AirSync-YYYY-MM-DD.log`，選單與檔案都使用本機時間並標註時區。校準日誌儲存播放狀態、取樣數量和到達時間差；麥克風取樣只在記憶體中處理。
  - **Auto HAL** 重新讀取當前輸出的時序。在新同步延遲可用時，重置聲學校準與手動微調。
- **自動識別系統語言（多語言支援）**
  - 預設自動跟隨 macOS 系統語言，完整支援 **English**、**簡體中文**、**繁體中文**、**日本語**、**한국어**（含系統 TCC 許可權彈窗多語言 `.lproj/InfoPlist.strings`），並可在選單欄右上角隨時切換。

---

## 架構概覽

AirSync 使用 Core Audio Process Tap 橋接本機音訊，無需安裝虛擬音效卡或更改系統完整性保護。系統繼續負責 AirPlay 傳輸。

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

若本機輸出鏈路慢於 HomePod（`L_local > L_homepod`），可切換至兜底路線 **P2（靜音分流）** 對 HomePod 側施加補償延遲。

---

## 執行要求

- **macOS 15.0+**（歷史真機環境為 macOS 27.2 Build `26B118` / Apple M4 Pro；當前版本驗證範圍見下方驗證摘要）
- 僅從原始碼構建時需要 **Xcode 16+ / Swift 6.0+**
- 與 Mac 處於同一區域網的 **HomePod / HomePod mini**
- **系統許可權**（均透過 macOS 標準彈窗由使用者主動授權）：
  - **系統音訊錄製**（雙輸出必需）：用於本地橋接系統音訊至 Mac 揚聲器。
  - **本地網路**：用於透過 Bonjour `_airplay._tcp` 發現 HomePod 身份。
  - CLI 在通用 AirPlay 輸出上需要你先核實控制中心顯示的接收器，然後顯式傳入 `--confirm-current-homepod`。
  - **麥克風**（可選）：僅在明確啟動「麥克風校準」或聲學測試命令時使用；許可權彈窗可能延長校準時間。

---

## 編譯與安裝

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

## 命令列用法

```bash
# 查看 CoreAudio HAL 设备与进程状态（只读）
.build/release/route-probe --outputs-only --processes

.build/release/route-probe --watch 15

# 列出物理 HomePod ID，再明确选择目标（替换下方示例 ID）
.build/release/airsync --list-homepods
export AIRSYNC_HOMEPOD_ID="AA:BB:CC:DD:EE:FF"

# 启动推荐 P1-B 双输出并执行一次性声学校准
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --delay-ms auto --calibrate

# 启动 P1-A 单聚合路线
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-single --delay-ms auto

# 微调延迟和本地增益，记录 JSONL 遥测
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --delay-ms auto --trim-ms -0.5 --gain 0.85 --telemetry-jsonl /tmp/airsync.jsonl

# P2 备用路线，可在本地延迟更大时延迟 HomePod
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p2 --delay-ms auto

# 单设备声学基准
.build/release/acoustic-bench --target builtin --reps 5 --amplitude 0.25
.build/release/acoustic-bench --target airplay --reps 5 --amplitude 0.30

# 60 分钟加速时钟漂移 / 抖动 / 断连重连仿真
.build/release/airsync --simulate-60m --json-out /tmp/m2-sim-60m.json

# 三偏移声学交叉验证，运行期间持续记录原始遥测
caffeinate -i python3 tools/soak-driver.py --homepod-device-id "$AIRSYNC_HOMEPOD_ID" \
    --mode p1-ring --duration-sec 3660 --probe-interval-sec 600 --calibrate \
    --out-json /tmp/airsync-current-soak.json --telemetry-jsonl /tmp/airsync-current-soak.jsonl
```

---

## 驗證摘要

[GitHub Actions](https://github.com/VailElla/AirSync/actions/workflows/ci.yml) 提供每次提交的構建和迴歸結果。硬體測試須按版本核對。舊版的單偏移資料無法確定有符號的到達時間誤差，當前驗證工具會交叉檢查三個偏移。

當前版本的證據與復現步驟見 [docs/PR1_AUDIT.md](docs/PR1_AUDIT.md)。歷史測量與架構調研保留在 [docs/VALIDATION.md](docs/VALIDATION.md) 和 [docs/RESEARCH.md](docs/RESEARCH.md)。

| 證據分類 | 適用範圍 |
|---|---|
| `MACOS_CI` | Release 構建/測試、Thread Sanitizer、應用簽名、交錯模擬效能比較；以審查報告中的提交和 Actions 執行記錄為準。 |
| `SIMULATED` | 路由身份/取消模型、生命週期、併發 DSP、漂移/抖動模擬，以及驗證工具的失敗檢測。 |
| `REAL_DEVICE` | 僅已有歷史記錄；本次版本的路由、聲學同步、CPU/RSS、物理重連及睡眠喚醒均為 `NOT_VERIFIED`。 |

soak 工具現在要求連續且新鮮的遙測、持續遞增的輸入/輸出回撥、完整試次、實際生效的 80/120/160 ms 探測偏移、以及三個偏移下相互一致的有符號誤差。每次收音保留最多六個間隔至少 5 ms 的峰。如果多條聲路都能解釋測量，工具按路由可用延遲最多反向調整 80 ms，核對實際生效值，並把複核試次納入誤差統計。仍有歧義時驗收失敗。證據缺失或驗收失敗返回非零狀態；歷史單偏移摘要不能替代本次驗收。

---

## 已知限制

- **AirPlay 固有延遲**。AirSync 讓 Mac 揚聲器與 HomePod 的緩衝延遲對齊（macOS 27.2 搭配 HomePod 2 時約為 325–370 毫秒）。適合音樂和有延遲補償的影片，不適合需要即時反應的遊戲或現場樂器監聽。
- **FairPlay DRM**。播放受保護的內容（如 Apple TV+）時，macOS 可能只向 Core Audio Process Taps 提供靜音訊號。
- **HomePod 休眠**。可在「控制中心 → 聲音」中選中它。

---

## 開源許可

本專案採用 [MIT License](LICENSE) 開源，`Sources/` 下所有程式碼均為獨立編寫的原生 Swift 程式碼。
