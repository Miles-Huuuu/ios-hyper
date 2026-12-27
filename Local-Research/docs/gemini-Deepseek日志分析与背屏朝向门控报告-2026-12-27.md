# DeepSeek 日志分析校验 + 背屏朝向门控设计报告

- **任务 ID**：`gm_1798365390876_3c7883`
- **日期**：2026-12-27
- **执行边界**：严格只读分析与方案设计（未修改任何业务源码、未执行 git 写操作、未构建、未刷机）。

---

## 一、结论摘要

### 1.1 DeepSeek 日志分析校验结论
- **核心发现属实，但归因需精准区分**：`Weather(VFX)` 的 10,368 条 `Missing reflection`（峰值 484 条/秒）和 1,036 条 `Global Constant Buffer`（峰值 48 条/秒）**不是** IOKit/IOGPU 服务未注册导致的偶然故障，而是本项目自定义 Metal 用户态实现（`ios-hyper/components/metal/src/metal_driver.m:2258-2268`）明确将 `*reflection = nil`（未实现 `MTLRenderPipelineReflection`）所致的**确定性能力缺失**。
- **`nil IOGPU device ref` 与 `Missing reflection` 为两个独立问题**：前者仅在 `L4387`（`17:49:48`）出现 1 次（`runningboardd` 调度 GPU 角色时拿到 nil），与 Metal 编译器反射元数据缺失无直接因果关系。本轮日志**不足以**仅凭 1 条非崩溃 Error 提高 `IOGPU stub` 的整体优先级。
- **渲染异常直接证据有限**：日志中仅在 `L837-839`（`17:49:41`）看到 3 条 `Weather(QuartzCore)[1094] <Error>: cannot add handler to 0 from 0 - dropping`。没有 `EXC_*`、`SIGKILL`、jetsam 杀进程或 GPU timeout。因此「10,368 条 Error 直接导致花屏/闪烁」属于**高置信度推测**而非日志直接证明的像素级结论。
- **`symptomsd` 噪声属实**：`Unexpected extended item type: 0, length: 0 contents {length = 0, bytes = 0x}` 共 **2,469 条**，峰值在 `17:50:19`（655/s）、`17:50:25`（634/s）、`17:50:20`（525/s）。同期内核 `HakiosGPU` 提交保持平稳（`847/704/706/705` submissions per ~5 s，单次 GPU 耗时 `3404–4986 us`）。

### 1.2 背屏朝向门控设计结论
- **推荐门控层级**：**内核 `rear_thread()` 为唯一总闸**（`ios-hyper/drivers/board/rear.c:349`），在计算 `want_power` 时统一接入朝向判定。这样可一次性覆盖 `reard`、`rear_power` sysctl、控制中心按钮、`rear_mirror` 与 boot-arg 全部路径，避免镜像模式绕过。
- **可配置开关**：建议新增 boot-arg `rear_face_gate=` 与只读/可写 sysctl `kern.hakios.rear_face_gate`：
  - `0`：关闭门控（保持现有行为）；
  - `1`：严格模式，仅 `ORIENT_FACE_DOWN=6` 允许亮屏，其余朝向（含 `FACE_UP=5`、竖屏、横屏）均熄屏；
  - `2`（推荐默认过渡值，或按用户强需求设为 `1`）：`ORIENT_FACE_UP=5` 强制熄屏，`ORIENT_FACE_DOWN=6` 允许亮屏，其余朝向按 `reard`/控制中心原有逻辑放行；`ORIENT_UNKNOWN=0` 时**失败安全放行**（避免 IMU 未启用/未定导致背屏永久变砖）。
- **防抖**：直接复用 `orientation_core.h` 已有的 `ORIENT_LP_SHIFT=3` 低通滤波与 `ORIENT_FLAT_PULL=574 / ORIENT_FLAT_HOLD=60 / ORIENT_MARGIN=180` 滞回，并在 `rear_thread()` 侧增加可选的 **300–500 ms 稳定时间防抖**，避免翻转瞬间闪屏。

### 1.3 与上一轮结论的合并
- **固件版本时间点判断**：日志窗口内 `[eb-sb]`、`[eb-app]`、`edgeback`、`return_home`、`bt_scan`、`TH_GUARD` 均出现 **0 次**（符合任务简报所述「用户正在刷入 `ec179ed`」的背景；不得将「日志里没有」当作问题已解决或代码未生效）。
- **蓝牙近场指标**：窗口内 `A2DP` 与 `packet flushed` 均为 **0 条**，而 `reard(MediaRemote)` 持续返回 `<Playing>`（`L731`, `L1469`, `L2380`, `L3239` 等）。这表明播放期间未触发 `packet flushed` 日志，但若要确认近场修复彻底生效，仍需在刷入 `ec179ed` 后结合蓝牙音频实听与更长窗口复测。

---

## 二、逐项证据（简报 §三 7 问校验）

1. **`Missing reflection` 是否为用户态 Metal 能力缺失？（直接证据）**
   - 日志证据：`L1` `Dec 27 17:49:40 iPhone Weather(VFX)[1094] <Error>: Missing reflection in RenderPipelineDescriptor(particle_quad_vert, particle_quad_frag)`，全量共 `10,368` 条，峰值 `17:50:33`（484/s）。
   - GCB 证据：`L9` `setViewDependantAndGlobalConstants: Missing Global Constant Buffer`，全量共 `1,036` 条，峰值固定在 `48/s`。
   - 源码直接证据：`ios-hyper/components/metal/src/metal_driver.m:2258-2268`：
     ```objc
     if (reflection != NULL) {
         *reflection = nil;   /* reflection is Metal's compiler's, and ours is nil */
     }
     ```
     异步重载 `metal_driver.m:2293-2308` 同样返回 `reflection = nil`；Mesh pipeline `metal_driver.m:2317-2328` 直接拒绝；文档 `ios-hyper/components/metal/docs/air.md:4224-4233` 亦明确记录因 `-compiler` 为 nil 导致 `[reflection arguments]` 为空。
   - **结论**：确定为自定义 Metal 用户态实现缺口，而非系统正常降级。

2. **`nil IOGPU device ref` 与 `Missing reflection` 是否同一根因？**
   - 日志证据：`L4387` `Dec 27 17:49:48 iPhone runningboardd(RunningBoard)[32] <Error>: setGPURole:pid: failed due to nil IOGPU device ref`（全窗口仅 1 条）。
   - **结论**：**两个独立问题**。`Missing reflection` 源于 `metal_driver.m` 未构造 `MTLRenderPipelineReflection`；`nil IOGPU device ref` 源于 IOKit `IOGPU` 服务未注册。仅 1 条非崩溃日志不足以单独提升 `IOGPU stub` 优先级。

3. **闪烁/花屏与 10,368 条 Error 的因果链（直接证据 vs 推测）**
   - **直接证据**：① `Weather(VFX)` 高频输出 `Missing reflection`（10,368）与 `Missing Global Constant Buffer`（1,036）；② `L837-839`（`17:49:41`）有 3 条 `Weather(QuartzCore)[1094] <Error>: cannot add handler to 0 from 0 - dropping`；③ `HakiosGPU` 内核提交正常（`L1745-1746`、`L11390-11391`、`L18487-18488`、`L23452-23453`）。
   - **推测（置信度：高）**：VFX 拿不到反射与全局常量缓冲后粒子/网格渲染异常或退化，导致天气页面闪烁/花屏。**验证方法**：关闭或跳过天气动态背景后观察是否消失；在 `metal_driver.m` 补齐最小可用 reflection stub 后复测天气 app。

4. **`symptomsd` 2,469 行日志风暴与性能对齐**
   - 日志证据：`L2003-2005` `symptomsd(NetworkStatistics)[187] <Error>: Unexpected extended item type: 0, length: 0 contents {length = 0, bytes = 0x}`，共 `2,469` 条。
   - 时间分布峰值：`17:50:19`（655/s）、`17:50:25`（634/s）、`17:50:20`（525/s）、`17:49:43`（262/s）、`17:50:24`（262/s）。
   - 与 GPU 提交周期对比：`HakiosGPU` 在 `17:50:23`（`L11391`）和 `17:50:33`（`L18488`）仍维持 `704` 与 `706` submissions/5s，未见明显抖动。**推测（置信度：中）**：对 GPU 主链路影响很小，主要增加 syslogd/CPU 轻微开销。

5. **DeepSeek 修复建议 1/2 对应文件与风险**
   - 建议 1（补全 Metal reflection）：`ios-hyper/components/metal/src/metal_driver.m`（`:2258-2308`）及编译器/AIR 反射解析路径。属于**用户态组件**，难度高、风险中（构造错误的绑定偏移会比返回 nil 更易渲染错乱）。
   - 建议 2（注册 IOGPU device ref）：涉及内核/IOKit 层 `IOGPU` nub stub 与用户态 `IOGPU.framework` 契约，难度高、风险高，建议维持既有优先级排期。

6. **报告遗漏项与新补丁标记**
   - `reard`：共 `264` 行，主要为 `MediaRemote` 轮询 `<Playing>` 状态（如 `L731`, `L1469`, `L2380`, `L3239`, `L5418`, `L7176` 等），未见 Error/Fault。
   - `chronod`：共 `1` 条 `<Error>`（`L6912` `ATXInfoTimelineDonationClient: Error reloading timeline ... NSCocoaErrorDomain Code=4099`），属低危 XPC 连接中断。
   - `SpringBoard(CoreBrightness)`：从 `L3840`（`17:49:48`）起重复 `error: unknown notification type (<private>)`，低危。
   - `thermal`：`L12356`（`17:50:23`）69.8 C、`L19322`（`17:50:34`）69.4 C，均为 `guard 5 (thermal=1: looking only)`。
   - 新补丁标记（`[eb-sb]` / `[eb-app]` / `edgeback` / `return_home` / `bt_scan` / `TH_GUARD`）：**0 条**（明确无出现）。

7. **与上一轮结论合并**
   - 当前日志抓取于 `17:49:40–17:50:40`，处于 `ec179ed` 刷入前/过渡期；`A2DP` 与 `packet flushed` 为 **0 条**，而 `reard` 显示播放器处于 `<Playing>`。

---

## 三、背屏朝向门控设计（简报 §四 7 问）

1. **门控层级**：放在内核 `ios-hyper/drivers/board/rear.c` 的 `rear_thread()`（`:349`）中计算 `want_power`，可同时约束 `reard`、`rear_power`、控制中心与 `rear_mirror`（`rear.c:465-472`）。
2. **其他朝向与可配置开关**：新增 boot-arg `rear_face_gate=` 与 sysctl `kern.hakios.rear_face_gate`：
   - `0`：禁用门控；
   - `1`：严格模式（仅 `ORIENT_FACE_DOWN=6` 允许亮屏）；
   - `2`：防误亮模式（`ORIENT_FACE_UP=5` 强制熄屏，`ORIENT_FACE_DOWN=6` 允许亮屏，其他已定朝向保持原有逻辑）。
   - 默认值建议先取 `1` 或 `2`（若严格按用户原话「正面朝上全黑，正面朝下才亮」，可默认 `1`，并保留 sysctl 运行时切回 `0/2`）。
3. **失败安全**：当 `sensors=0` 未启用、IMU 丢失或 `hw.sensors.orientation == ORIENT_UNKNOWN (0)` 时，**默认放行（不强关背屏）**，避免硬件未就绪时背屏永久黑屏；`orientation_hid=0` 不影响 `hw.sensors.orientation` 更新（`imu.c:768`），故门控仍可用。
4. **防抖与滞回**：复用 `orientation_core.h` 的 `ORIENT_LP_SHIFT=3`、`ORIENT_FLAT_PULL=574`、`ORIENT_FLAT_HOLD=60`、`ORIENT_MARGIN=180`；并在 `rear_thread()` 侧增加 **400 ms**（或 2–3 次轮询）的稳定时间窗口，避免翻身瞬间背屏闪烁。
5. **与亮度/绘制协同**：gate 关闭时执行 `rear_panel_off()`（DCS 0x28 + 0x10）；`rear_mirror_gen` 仅在开启/切换模式时递增，避免关闭期间无谓重绘；可选在 `reard.m` 读取 `kern.hakios.rear_face_gate` 与 `hw.sensors.orientation`，当门控关闭时暂停帧绘制以省电/降 GPU 负载。
6. **可观测性**：在 `rear_thread()` 状态切换时打印：
   `say("rear: face gate: ori=%d gate=%d -> %s\n", ori, gate, allowed ? "allow" : "block");`
7. **下一轮落地清单（本轮不改码）**：
   - `ios-hyper/drivers/board/imu.c`：导出只读内核函数（如 `int hakios_imu_orientation(void)` 返回 `shown_orientation`），或在 `rear.c` 中 `extern volatile int32_t shown_orientation;`。
   - `ios-hyper/drivers/board/rear.c`（`:99-137`、`:342-372`、`:455-475`）：新增 `rear_face_gate` 变量、sysctl `kern.hakios.rear_face_gate`、boot-arg `rear_face_gate=` 解析、400 ms 防抖逻辑与 `say()` 日志。
   - （可选）`ios-hyper/components/rear/reard.m`：在绘制主循环检查门控状态以跳过无效绘制。
   - 同步 WSL 后仅需 `ONLY=kernel`（若改 `reard.m` 则加 `small`/对应组件）构建新 boot 并刷入验证。

---

## 四、风险、歧义与待确认项

1. **boot cmdline 的 `sensors=` 值**：需在实机上确认当前 `sensors=` 是否非 0，否则 `hw.sensors.orientation` 恒为 0，门控将走失败安全分支。
2. **「其他朝向」体验取舍**：竖屏/横屏手持时用户是否希望背屏熄灭，需确认默认取 `1`（仅正面朝下亮）还是 `2`（仅正面朝上强制全黑）。
3. **文件 app 未被抓到**：本轮日志窗口无 `DocumentsApp` 活动，需单独重抓 `--grab 120`。

---

## 五、实机验证方法

1. 刷入含朝向门控的新 boot 后，查看 syslog 中 `rear: face gate:` 与 `imu:` 日志。
2. **正面朝上**平放桌面 >1 s：确认打印 `ori=5 ... -> block` 且背屏熄灭。
3. **正面朝下**平放/朝向自己 >1 s：确认打印 `ori=6 ... -> allow` 且背屏点亮。
4. 通过 `sysctl kern.hakios.rear_face_gate=0` 验证可随时回退到原有行为。
