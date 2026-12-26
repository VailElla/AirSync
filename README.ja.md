<p align="center">
  <a href="./README.md">English</a> &nbsp;·&nbsp; <a href="./README.zh-CN.md">简体中文</a> &nbsp;·&nbsp; <a href="./README.zh-TW.md">繁體中文</a> &nbsp;·&nbsp; <strong>日本語</strong> &nbsp;·&nbsp; <a href="./README.ko.md">한국어</a><br>
  <a href="./README.es.md">Español</a> &nbsp;·&nbsp; <a href="./README.fr.md">Français</a> &nbsp;·&nbsp; <a href="./README.de.md">Deutsch</a> &nbsp;·&nbsp; <a href="./README.ru.md">Русский</a> &nbsp;·&nbsp; <a href="./README.pt-BR.md">Português</a>
</p>

[![AirSync for Mac and HomePod](docs/images/airsync.jpg)](https://github.com/VailElla/AirSync/releases/tag/v1.3.0)

# AirSync

**あなたのMacスピーカーとHomePodを一緒に使って、同じ曲を再生しましょう**。AirSyncはmacOSメニューバー内にあり、あなたの既存のAirPlay接続を利用します。両方のスピーカーの音量キーで調整するか、自分に最も近いスピーカーのみ音量を下げてください。

**[Mac用ダウンロード](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-1.3.0-macOS-universal.zip)** · [24秒のデモ動画（中国語）（MP4）](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-24s-zh-CN.mp4) · [リリースノートおよびチェックサム](https://github.com/VailElla/AirSync/releases/tag/v1.3.0) · [ソースからビルド](#ビルドとインストール)

[![macOS](https://img.shields.io/badge/macOS-15%2B-blue.svg)](#要件)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#ビルドとインストール)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

## 初回再生

1. ダウンロードファイルを解凍し、**AirSync**をApplicationsに移動して開く。Macのメニューバーでラップトップとスピーカーのアイコンを探す。
2. **Control Center → Sound**でHomePodを選択する。デフォルトでは、AirPlayに切り替えるとAirSyncが起動する。メニューバーから**Sync**を選択することもできる。プロンプトが出たらSystem Audio Recordingを許可する。
3. 音量キーで両方のスピーカーを制御するには**Synced**を選択し、各スピーカーを個別に調整するには**Separate**を選択する。

ビートが少し離れているように聞こえる場合は、音楽と動画を一時停止し、次に**マイクキャリブレーション**を選択してください。通常の再生ではマイクはオフのままになります。AirSyncはローカル再生をAirPlayに合わせるために遅延させるため、AirPlay独自の遅延はそのまま残ります。

> ユニバーサル版はApple SiliconおよびIntel Macをサポートしています。これは一時的な署名であり、Appleによる公証は行われていません。macOSはこれをブロックする可能性があります。以下ではソースからビルドすることもできます。デモではアニメーションディスプレイと波形が使用されています。物理デバイスのテスト状況については[検証概要](#検証概要)をご覧ください。

## 主な特徴

- **自動再生と複数出力（メニューバー）**
  - **AirPlayがデフォルトの場合は自動同期する**はデフォルトで有効化されている。AirSyncは起動時および出力が変更される際に、デフォルトのメディア出力をチェックする。手動で停止すると、その接続の自動再起動を抑制する。AirPlayを再度選択するか、切り替えボタンを切り替えて再起動する。ログイン時に起動を有効にすると、リスナーを利用可能に保つ。
  - **同期先**では、互換性のあるスピーカーと有線、USB、Bluetooth出力のいずれかの組み合わせを選択できる。すべてをクリアするとAirPlayのみになる。選択肢はデバイスUIDによって記憶される。切断されたデバイスは削除するまでチェック状態が維持される。Bluetoothのレイテンシーはプロファイルによって異なる場合がある。
  - P1モードの両方は複数の出力をサポートします。アクティブな出力ごとに、音量と遅延のスライダーがそれぞれ用意されています。遅延は0.5ms単位で調整できます。**Auto**は、そのデバイスの遅延のみを再計算し、そのトリムと保存済みの校正値をクリアします。マイク校正またはP2には、ローカル出力を1つだけ選択してください。
  - **Sync to**の隣にあるフィルターでは、仮想デバイスと集約デバイスが表示されます。選択したデバイスは表示状態を維持します。セクションタイトル上にホバーするとヘルプが表示されます。**Diagnostics**を展開すると、ルーティングオプション、リアルタイム統計、ログが表示されます。
  - 他のAirPlayレシーバーも自動再生をトリガーします。識別できないルートはセッション専用の遅延設定を使用し、名前付きHomePodプロファイルは変更されません。

- **音響的にタイムアラインメントされたデュアル再生 (`P1-B` / `P1-A` / `P2`)**
  - HomePodをAppleのネイティブ出力経路に維持する。歴史的なmacOS 27.2の設定では、48 kHzバッファリングリアルタイムエンジン（`128f` / `2.67 ms`）が報告されていた。
  - **HomePodデバイススコープのCore Audio Process Tap**（`stream = 0`、自身のPIDを除く）を介して音声をMacスピーカーに接続し、他の出力からのシステムアラートを重複させないようにする。
  - -非ブロッキングSPSCリングバッファ、保護されたコールバック予約、低速PI制御、三次Hermite ASRCが独立クロックドリフトを補正する。現在のシミュレーションおよび物理的証拠にはそれぞれ受け入れゲートがある。
  - macOS 27.2の適応型`kAudioStreamPropertyLatency`シフト（`15,600f ↔ 17,760f`）を、クリック不要の上昇カーネルクロスフェードで自動的に追跡。
- **同期・独立したシステム音量制御**
  - 同期中、マスターおよびマスターミュートはAirPlayおよびすべてのアクティブなローカル出力を制御する。各出力には個別の制御もある。**Match**は調整可能な出力をAirPlay音量に合わせる。
  - **Synced**モードでは、システム音量キーはアクティブな出力を一緒に調整しつつ、それらの相対レベルを保持する。**Separate**モードでは、音量キーはデフォルト出力のみを調整する。
- **1つのAirPlay接続で3つのリスニングモード**
  - HomePodを接続した後、**Mac Only**、**Sync**、または**HomePod**を選択してください。Mac OnlyはHomePodのハードウェアミュートを確認し、整列遅延を回避します。P1-Bは約25msのリングバッファに加えて通常のデバイス遅延を保持します。HomePodモードでは、同じルートがまだ有効な状態の間、ローカルブリッジを停止し、以前のミュートを復元します。
  - Start Syncは、すでに接続されているAirPlay出力をワンクリックで追随します。AirSyncは、記載されていないAVFoundationシステム音声コンテキストを選択的に読み取り、物理的な受信機IDをBonjourと一致させます。そのクエリが利用できず、HALが「AirPlay」のみを報告する場合、HAL遅延を自動的に適用します。不明な接続に対する音響キャリブレーションおよびトリムは、そのセッションにのみ適用されます。名前付きデバイスプロファイルは別途保持されます。
  - **HomePodを切断**すると、システム出力を選択したローカルスピーカーに戻します。
- **オプションのワンクリック音響マイクキャリブレーション**
  - キャリブレーション前に音楽と動画を一時停止。AirSyncはマイクを開く前に、選択した出力を再生用としてチェックする。どちらかのスピーカーの音量が10%未満を示す場合、調整するスピーカーを特定する。測定中には、チルップ間の余分な再生や、チルップが対応できる量を超える信号の有無をチェックする。繰り返し行われるマイク測定では、より静かなスピーカーを少し上げるか、マイクを近づけるよう促す。拒否された測定値は、以前の遅延を保持する。
  - 要求に応じて、AirSyncは3つの検証済み遅延オフセット（+75、+125、+170 ms）それぞれで2回の静かなチルク音を再生する。繰り返し到着する音が一致しない、または欠落している場合、グループを1回再試行し、結果が一貫した遅延を示す場合にのみ補正を保存する。並行到着が最初の発音者として同じオフセットで3つすべてに合致する場合、AirSyncは実現可能な4番目のオフセットで到着順を逆転させ、測定を繰り返して、直接音と後からの反射音を区別できる。測定後、マイクは閉じる。較正と手動調整は物理的なHomePodに限定され、両デバイスのUID、モード、音声フォーマットは30日後に有効期限が切れ、切断、スリープ、フォーマット変更時に無効化される。不明なレガシーグローバル値は再利用されない。
  - メニューバーの診断情報は、Macのローカル日付、時間、UTCオフセットを使用して`~/Library/Logs/AirSync/AirSync-YYYY-MM-DD.log`に追加されます。校正診断にはタイミングと信号統計が含まれます。マイクサンプルはメモリに保持されます。
  - **Auto HAL**は現在の出力を検査し、得られた整列がサポートされる場合には保存された音響オフセットと手動トリムをリセットします。
- **自動システム言語検出 (i18n)**
  - **英語**、**簡体中文**、**繁体中文**、**日本語**、**한국어**の間で、macOSシステムの言語を自動的に検出します（`.lproj/InfoPlist.strings`を介したローカライズされたmacOSシステムTCC許可ダイアログも含む）。アプリ内言語切り替え機能（`Follow System`がデフォルト）があります。

---

## アーキテクチャ概要

AirSyncはローカル再生にCore Audio Process Tapを使用する。AirPlayはmacOSが処理する。インストールする仮想オーディオドライバーはなく、System Integrity Protectionは有効のままである。

```text
                        macOS System Audio
                                │
                 ┌──────────────┴──────────────┐
                 │ (untouched Default Output)  │ (HomePod device-scoped tap,
                 ▼                              │  stream=0, excluding own PID)
    Apple Native HomePod Path                  ▼
  (48 kHz, 128f, macOS 27.2          AirSync Local Bridge (P1)
   buffered realtime engine)         ├─ P1-B (Default): Tap-only -> Lock-Free SPSC Ring
                 │                   │     + Seqlock Timestamp Fill + Slow PI + Cubic ASRC
                 │                   │     + FractionalDelayLine + GainSmoother
                 │                   └─ P1-A: Single-Aggregate (HAL drift)
                 │                         + FractionalDelayLine + GainSmoother
                 ▼                             ▼
              HomePod                 MacBook Pro Speakers
                 └──── Acoustic Time Alignment ────┘
```

代替経路 **P2**（`--mode p2`、ミュートタップ + スタックされていない `BuiltIn + AirPlay` アグリゲート）も、ローカル経路がHomePod（`L_local > L_homepod`）より遅い環境、つまりP1が物理的に負の遅延を適用できない環境に対して含まれている。

---

## 要件

- **macOS 15.0以降** (歴史的デバイス測定値は macOS 27.2 Build `26B118`、Apple Silicon M4 Proを使用；下記の検証概要を参照)
- **Xcode 16以降 / Swift 6.0以降** — ソースビルド専用
- **HomePod / HomePod mini** — 同じWi-Fiネットワーク上
- **macOS権限** (標準macOSのプロンプトを通じて透明に要求される — AirSyncはTCCを迂回しない):
  - **System Audio Recording** *(デュアル出力同期には必須)*: Macブリッジ用のローカルシステム音声をキャプチャする。
  - **Local Network**: Bonjour `_airplay._tcp` を介してHomePodの識別情報を検出する。
  - 汎用的AirPlay出力の場合、Control Centerで実際の受信機を確認し、ライブCLIまたはソーキングドライバーに `--confirm-current-homepod` を明示的に渡すこと。
  - **マイク** *(オプション)*：明示的な**マイクキャリブレーション**または音響テストコマンドの際にのみ使用し、通常の再生中には決して使用しない。許可プロンプトはキャリブレーション時間を延長することがある。

---

## ビルドとインストール

```bash
# 1. Clone repository
git clone https://github.com/VailElla/AirSync.git
cd AirSync

# 2. Build all targets & run the full test suite (release)
swift build -c release
swift test -c release

# 3. Build & install AirSync.app into /Applications (optional: pass --sign "<Apple Development Identity>")
./tools/build-app-bundle.sh --install
open /Applications/AirSync.app
```

> **ヒント:** `--sign "<Your Apple Development Identity>"` を渡すと、再ビルドを繰り返しても macOS TCC 権限が安定し、一時的な再入力が不要になります。

---

## CLI 使用法

### 1. 読み取り専用 HAL & クロック基準プローブ

```bash
.build/release/route-probe --outputs-only --processes
.build/release/route-probe --watch 15
```

### 2. デュアル出力 CLI (`airsync`)

```bash
# List physical HomePod IDs, then select the intended device explicitly
.build/release/airsync --list-homepods
export AIRSYNC_HOMEPOD_ID="AA:BB:CC:DD:EE:FF" # replace with the selected device ID

# Recommended P1-B (decoupled lock-free SPSC ring + slow PI + cubic Hermite ASRC)
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --delay-ms auto --calibrate

# Alternative P1-A (single-aggregate with HAL drift correction; software ASRC disabled)
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-single --delay-ms auto

# Fine acoustic trim (ms), custom local gain & JSONL telemetry
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --delay-ms auto --trim-ms -0.5 --gain 0.85 --telemetry-jsonl /tmp/airsync.jsonl

# Fallback P2 (muted tap + dual-slot aggregate; supports delaying HomePod if L_local > L_homepod)
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p2 --delay-ms auto

# Accelerated 60-minute DSP drift / jitter / reconnect simulation
.build/release/airsync --simulate-60m --json-out /tmp/m2-sim-60m.json
```

### 3. 音響較正および長時間連続テスト工具

```bash
# Single-device acoustic baselines
.build/release/acoustic-bench --target builtin --reps 5 --amplitude 0.25
.build/release/acoustic-bench --target airplay --reps 5 --amplitude 0.30

# Reproducible continuous real-device soak with periodic non-restarting acoustic checks
caffeinate -i python3 tools/soak-driver.py --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --duration-sec 3660 \
    --probe-interval-sec 600 --calibrate \
    --out-json /tmp/soak-60m.json --telemetry-jsonl /tmp/soak-60m.jsonl
```

---

## 検証概要

[GitHub Actions](https://github.com/VailElla/AirSync/actions/workflows/ci.yml)はコミットごとのビルドと回帰テストを報告する。過去の単一オフセット測定では到着誤差の符号を特定できない。現在のツールは3つのオフセットをチェックする。

Revision固有の証拠および再現手順は [docs/PR1_AUDIT.md](docs/PR1_AUDIT.md) に保持されている。歴史的なデバイス測定値およびアーキテクチャ研究は、[docs/VALIDATION.md](docs/VALIDATION.md) および [docs/RESEARCH.md](docs/RESEARCH.md) に残っている。

| 証拠クラス | 範囲 |
|---|---|
| `MACOS_CI` | リリースビルド/テスト、Thread Sanitizer、バンドル署名、インターリーブシミュレーションタイミング；正確なコミットと、レビュー報告書内で実行されるActionsは参照してください。 |
| `SIMULATED` | ルーティングID/キャンセルモデル、ライフサイクルおよび並行DSP回帰テスト、決定論的ドリフト/ジッターワークロード、エビデンスゲートのネガティブケース。 |
| `REAL_DEVICE` | 歴史的記録のみ；現在リビジョンのルーティング、音響アライメント、CPU/RSS、再接続およびスリープ/ウォークは引き続き`NOT_VERIFIED`です。 |

ソーキングツールは現在、新鮮な継続的なテレメトリが必要であり、入力/出力コールバックを進め、すべての要求された試行、確認済みの80/120/160 msのプローブオフセット、および3つのオフセット全体における一貫した符号付き残差を必要とする。各キャプチャでは最大6個のピークを保持し、5 msの間隔を保つ。複数の経路が一致する場合、ツールは最大80 msの逆ステップを要求し、自身のレンダリング遅延を確認し、逆試行を残差分布に含める。未解決のエコーは検証に失敗する。欠落または失敗した証拠は非零のステータスを返す。過去の単一オフセットの要約は、この検証に代わるものではない。

---

## 既知の制限

- **AirPlayのベースレートアービトランスはAirPlayに内在するものです:** AirSyncはMacスピーカーをHomePodのネイティブバッファリングレートに合わせます（`~325–370 ms`）。音楽やレートアービトレーション付きビデオに最適で、Twitchゲームやライブ楽器モニタリングには向いていません。
- **FairPlay DRMストリーム:** 保護されたDRM再生（例：Apple TV+）は、macOSの仕様によりCore Audio Process Tapsによって無音になる可能性があります。
- **休止状態のHomePod:** コントロールセンター → サウンドで選択してください。

---

## ライセンス

[MITライセンス](LICENSE)の下でリリースされています。`Sources/`内のすべてのソースコードはクリーンルームSwiftです。
