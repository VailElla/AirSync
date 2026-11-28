# PR #1 全面审查与修复

审查基线：`f04cb8cb53035995ec64c7791c2d2a0699d41c4a`。本次修改保留 Apple 原生 HomePod 输出与 P1-B 的设备级 Process Tap、独立本地输出、环形缓冲区及漂移控制架构。

## 修复范围

| 根本问题 | 修复后的约束 | 回归覆盖 |
|---|---|---|
| 任意 AirPlay 输出被当作目标 HomePod；通用 HAL UID 可被复用 | 用 Bonjour 的稳定 device ID 绑定用户选择；实时核对 HomePod 型号与发现记录，再用原生输出选择器的选中行及连续 HAL 读数确认 | `RouteSafetyTests` |
| CLI 接受任意当前 AirPlay 输出而无法证明物理目标 | 真实运行显式要求 `--homepod-device-id`；`--list-homepods` 只读列出 ID；`--verify-homepod` 仅执行身份/路由确认；确认与启动间保留默认路由监听 | CLI 拒绝路径与路由模型；真实 AX 待验证 |
| 同名设备被字典覆盖；模糊子串匹配选错设备 | 按物理 ID 合并网络接口，保留同名设备；精确名称/有限后缀匹配，无法区分则拒绝自动切换 | `RouteSafetyTests` |
| 切换成功后立即重试，或取消后旧写操作覆盖新操作 | 路由操作串行化；每次请求最多一次接收器写入；取消后停止后续动作并丢弃结果；已投递但未确认的动作必须先只读排空 | `RouteSafetyTests` |
| Accessibility 单次 IPC 越过阶段 deadline | 每个具体 AX 对象设置短 messaging timeout，并共享单调时钟预算；不把超时当作“没有执行” | `RouteSafetyTests` 验证 deadline/cancel 模型；真实 AX IPC 超时及布局待验证 |
| 清理过程终止用户自己的设置窗口或误关新窗口 | 不终止 System Settings，不发送全局 Escape，不关闭无法证明归属的输出面板；最多保留一份 pending AX 引用直到确认 | 源码审查；真机交互待验证 |
| 校准值和手动 trim 跨 HomePod/本地输出/路由模式误用 | 按物理接收器 ID、两个 UID、路由模式、采样率、声道和 buffer 格式保存；旧全局配置不迁移 | `CalibrationProfileTests` |
| 格式变化后把新测量保存到旧 UI 快照的 key | 开始、成功启动、校准完成时读取实际设备格式；引擎复核启动上下文及测量期间的格式/延迟变化 | `CalibrationProfileTests`、`EngineLifecycleRegressionTests` |
| 断线/睡眠失效事件被 UI generation 丢弃；旧 ACK 又把失效值写回 | 持久校准同步失效，按设备组合/模式递增 revision；异步校准与 trim 只有在同一锁内通过 revision 校验才保存；UI 更新另校验会话版本；配置 30 天有效期 | `CalibrationProfileTests` |
| 旧启动、旧校准、旧监听器回调污染新会话 | 分离 session、pipeline、calibration 的 generation；界面也在启动、停止、选设备、取消和退出时更换 generation | `EngineLifecycleRegressionTests` |
| HAL 监听重复注册、旧 stream ID 留存、遗漏 buffer/safety/format 通知 | 生命周期在同一队列执行，去重注册、重绑 stream、过滤过期回调；保留删除失败的 block/queue，禁止同地址重复注册并有限重试；监听失败不继续显示受监测的有效桥接 | `EngineLifecycleRegressionTests` 与监听故障注入测试 |
| 重连、唤醒自动选择第一个 AirPlay；用户外部切换被抢回 | 恢复前重新验证原目标；外部默认输出选择受到尊重；离线目标保留选择并撤销确认状态 | 状态机/路由模拟；物理循环待验证 |
| 设备级 tap 失败后静默降级为全局 tap | 直接报告失败，避免系统提示音回声、错误采集范围及原生路径语义改变 | 源码审查、错误路径回归 |
| 音量监听旧回调、对象 ID 复用、失败写入被当成成功 | 控制器串行化并核对 UID；引擎与空闲控制器交接所有权；只同步实际发生变化的属性，读取硬件实际结果 | `AudioSafetyRegressionTests` |
| 消费者复制期间生产者环绕覆盖形成数据竞争 | 每个回调一次无等待预约/保护；生产者不等待消费者，样本拷贝及插值循环不加锁 | 并发覆盖回归、Thread Sanitizer、交错性能基准 |
| NaN、无穷值、异常格式或容量导致崩溃/错误音频 | DSP 输入防护；启动前校验 Float32 格式、有限采样率及缓冲容量；不可实现的校准不报告成功 | `AudioSafetyRegressionTests`、`EngineLifecycleRegressionTests` |
| P1-B 请求延迟低于环形缓冲下界，DSP 实际夹限而 UI 仍显示请求值 | 所有启动、手动、HAL 自适应及重连路径统一校验有效总延迟；base/trim 支持原子更新；UI 只保存引擎确认后的实际 trim | `EngineLifecycleRegressionTests`；GUI 交互待验证 |
| 大 HAL block 超过固定 ring 预算；混合多缓冲布局被误当作普通 stereo | 保留 25 ms 默认 ring，启动要求 producer + consumer + 8 frames 不超过目标填充；只接受明确支持的布局；驱动实际回调越界时即时静音、记录 fault，再由控制路径清理 | `EngineLifecycleRegressionTests` 的真实 C callback 模拟 |
| 麦克风/afplay 取消后继续运行或资源释放失败仍报成功 | 单调时钟超时、每阶段取消检查、defer 复位；停止完成等待校准清理，清理失败返回错误 | 早取消/无权限路径模拟；真实 TCC/设备清理待验证 |
| 模拟和真机工具缺数据、超时或写证据失败却退出成功 | 失败返回非零；声学试次必须完整；soak 检查时长、非静音比例、UR/OR、所有检查点及 P95；临时文件安全创建 | `Tests/ToolingTests` 与 CI CLI 检查 |
| 旧单偏移方法把 160 ms 误差/房间回声误判为对齐 | 三个实际生效的 80/120/160 ms 偏移交叉求解；保留全部原始试次；从完整遥测重新检查物理 ID、模式、音量/静音、实际延迟和每个探测阶段 | `Tests/ToolingTests`；真实声学结果待验证 |
| 诊断工具在 MainActor 运行 TCC 阻塞 API、吞掉证据写入/清理失败 | 后台执行诊断生命周期，有限参数与格式校验；保留停用的未注销 callback 上下文，失败停止矩阵；不同采样率时归一化时钟漂移 | `DiagnosticProbeTests` 与 CLI 拒绝路径；实际驱动失败待验证 |

## 证据与边界

`REAL_DEVICE` 表示在真实 Mac 与 HomePod 上取得的声学/路由证据；`SIMULATED` 表示确定性模型或模拟 I/O；`MACOS_CI` 表示 GitHub macOS runner 的构建、单元测试、线程检查及签名检查。

本轮执行环境为 Linux，未取得用户 Mac/局域网 HomePod 的可调用执行通道。因此，原有 `docs/evidence/real-*.json` 是历史基线，不能证明本次提交的真实切换、音质或同步指标已经通过。CI 不伪造 HomePod，也不打开麦克风。

已验证源码提交：[`b6951130`](https://github.com/VailElla/AirSync/commit/b6951130cbcfb12f058ca53bb3171f556b499299)。[完整 CI 运行](https://github.com/VailElla/AirSync/actions/runs/46116012148) 在 macOS 15.8.2 arm64、Swift 6.1.2 上通过。确切提交、证据范围及校验和见 [pr1-review.json](evidence/pr1-review.json)，原始性能数据见 [pr1-dsp-performance.json](evidence/pr1-dsp-performance.json)，原始日志保存在 [pr1-ci](evidence/pr1-ci)。本报告与证据文件是在源码验证后追加，不改变已测源码。

| 验证项 | 本轮结果 | 证据分类 |
|---|---|---|
| 全部 Release 目标编译 | 通过，无源码编译 warning | `MACOS_CI` |
| Release 测试 | 109 项执行通过；1 项 callback 基准在单独阶段执行 | `MACOS_CI` / 模拟测试 |
| Thread Sanitizer | 108 项执行通过，无 race 报告；单线程长期漂移由 Release 覆盖，callback 基准单独执行 | `MACOS_CI` |
| Python 验证门禁 | 28 项通过 | `SIMULATED` |
| CLI 错误路径 | 9 项非零退出检查通过；help 与只读 HAL 快照正常 | `MACOS_CI` |
| 应用打包与 strict codesign | 通过 | `MACOS_CI` |
| 60 分钟模拟，7 对交错 CPU 比值中位数 | **0.933316，降低 6.67%**；7 对均低于基线，零 UR/OR，12 次模拟重连 | `SIMULATED` |
| 生产 P1-B C callback，7 对交错 CPU 比值中位数 | **0.956762，降低 4.32%**；7 对均低于基线，信号抽样检查一致，零 UR/OR | `SIMULATED_CALLBACK` |
| 独立双向 jitter / +50 ppm 模拟 | 填充误差 P95 **0.162929 ms**，零 UR/OR；此数值不是声学到达误差 | `SIMULATED` |
| 当前版本 HomePod 真机验收 | 未执行 | `NOT_VERIFIED` |

前一轮曾测得 callback CPU 增加 5.12%，没有把宽容差门禁通过当作“无回退”。连续区间复制优化后，上述最终同机测量已不再观察到该回退。结论仅适用于已测工作负载，不外推为所有真机、端到端启动或功耗的保证。

### Accessibility 的平台限制

Apple 明确说明：`AXUIElementSetMessagingTimeout` 对某个对象的设置不传递给其他对象；`AXUIElementPerformAction` 返回 `cannotComplete` 并不一定表示动作没有执行。因此不能在收到超时后盲目再点击一次。

本实现采用每对象 timeout、串行请求和只读排空。无法确认已投递动作结束时，后续自动路由写入暂停；后续新的显式请求可重新打开原生输出面板读取确认状态，禁止借此再选择另一个接收器；已经取消的请求只能读取现存面板，不能重新打开 UI。未确认期间最多保留一份 pending AX 引用直到确认。系统设置中的待处理动作可能需要先由系统完成或由用户处理。这是公共 API 无法撤销已投递操作的边界，不是已取得真机通过证据的功能。

官方资料：

- [AXUIElementSetMessagingTimeout](https://developer.apple.com/documentation/applicationservices/1459345-axuielementsetmessagingtimeout)
- [AXUIElementPerformAction](https://developer.apple.com/documentation/applicationservices/1462091-axuielementperformaction)

CoreAudio 的同步驱动/TCC 调用也不能由应用强制撤销。将它们移出 MainActor、阻止过期结果生效，并不等于承诺系统 IPC 的硬超时。若驱动拒绝注销 callback，保留已经停用的上下文以避免 use-after-free，报告清理失败并阻止重复创建；这类故障隔离不应被描述成“任何驱动错误下都零资源残留”。

### 性能范围

`tools/compare-dsp-performance.py` 在同一 runner 对基线与修复版各预热一次，再交错运行 7 次 Release 60 分钟模拟，保存每次 wall/CPU 时间、误差、UR/OR 和重连状态机结果。CPU 配对中位数比值上限为 1.10，wall 为 1.15，模拟 P95 相对基线增加不得超过 0.001 ms。阈值用于容纳 CI 噪声；通过不等于证明所有硬件上绝无回退。

另以同一份 XCTest 在修复版和历史工作树执行真实 P1-B C IOProc 函数，预分配模拟音频缓冲，测量 callback 内的复制、峰值、ring、PI、ASRC、delay 与 gain 路径。该项标为 `SIMULATED_CALLBACK`，不触碰 HAL 驱动或扬声器，不代表系统调度、真机 CPU/RSS 或音质。

修复读写竞争后发现的复制开销，采用按 ring wrap 拆分连续区间来优化，保留原有原子保护及 ASRC/PI/Hermite/gain 数学。`RingCopyRegressionTests` 核对环绕、超容量写入、声道布局及 Float32 位模式，性能结论以最终同机测量为准。callback 基准比较每个 block 的抽样 checksum、最终 RMS/声道对称性、完整回调计数与 UR/OR，不宣称整段 PCM 已逐样本比较。

原 PR 的 10 ms HAL 扫描基准只测快照读取，不能代表加入必要目标身份确认之后的整个启动过程。通用 AirPlay UID 需要 AX 确认，整体启动延迟必须单独在真机测量。音频实时路径、AX 控制路径、声学同步分别报告，不互相代替。

## 复现

```bash
swift build -c release
swift test -c release
swift test --sanitize=thread --skip DSPUnitTests.testClockDrift60MinPositiveAndNegativeDrift
python3 -m unittest discover -s Tests/ToolingTests -v
./tools/build-app-bundle.sh
codesign --verify --deep --strict build/AirSync.app
```

Release 完整执行长期漂移测试；Thread Sanitizer 跳过该单线程长模拟，保留并发环形缓冲、监听生命周期、路由和其余 DSP 回归。

性能比较：为基线提交创建独立 worktree，分别构建 Release `airsync`，再按 CI 的命令调用 `tools/compare-dsp-performance.py`。不以不同机器、不同优化级别或单次耗时作性能结论。

## 真机验收仍需执行

1. 在当前已连接 HomePod 上验证目标行读取、重复开始/取消、切本地、切回原目标；记录 macOS 版本、目标 ID、最终 HAL UID 和时间。
2. 两台 HomePod、一个其他 AirPlay 设备、同名设备、重命名、UID 重建：核对每次目标身份；同名无法区分时应明确失败。
3. 切换期间退出、睡眠、取消、修改选项；Accessibility 无授权、Settings 无响应、请求超时后再次操作：不得由过期任务改写当前状态。
4. 每个设备组合/模式独立校准；切换本地输出/采样率后不能沿用旧校准或 trim；取消校准及退出后麦克风必须停止。
5. 物理断线重连至少 10 次、睡眠唤醒、独立/同步音量、静音及系统提示音；确认 Apple 原生输出始终保留。
6. 对最终提交执行完整 60 分钟 P1-B 声学 soak、同机启动延迟与 CPU/RSS 比较，记录原始试次和拒绝的试次。

这些项目未取得本轮证据前，状态为 `NOT_VERIFIED`，不以历史报告或状态机模拟替代。
