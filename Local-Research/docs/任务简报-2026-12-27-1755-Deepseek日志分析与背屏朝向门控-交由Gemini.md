# 任务简报：DeepSeek 抓取日志的问题分析 + 背屏朝向门控设计（交由 Gemini）

- 时间：2026-12-27 17:55
- 当前状态：用户正在返回 HyperOS 刷入上一轮 `ec179ed` 构建的 boot（`out/boot_b-avb.img`，SHA `a898f94b…`）。
- **本轮边界：只读分析与方案设计。禁止改源码、禁止 git 写操作、禁止构建、禁止刷机。** 用户原话「你先让 gemini 分析问题」，故本轮不产生新的 boot 产物，避免与正在刷入的镜像不同步。

## 一、输入文件（路径已核实）

| 用途 | 实际路径 |
|---|---|
| DeepSeek 分析报告 | `C:\Users\Yue\Documents\Hyper-IOS\Deepseek提取日志\分析报告-20261227-1750.md`（71 行，4,883 B） |
| 原始 syslog | `C:\Users\Yue\Documents\Hyper-IOS\Deepseek提取日志\ios-syslog-20261227-1750.txt`（25,315 行，4,054,589 B） |
| 抓取脚本副本 | `C:\Users\Yue\Documents\Hyper-IOS\Deepseek提取日志\usbmux_syslog_grab.py` |
| 上一轮 Gemini 报告（参照） | `C:\Users\Yue\Documents\Hyper-IOS\docs\gemini-网易云日志分析报告-2026-12-27.md` |
| 性能优化研究（参照） | `C:\Users\Yue\Documents\Hyper-IOS\docs\性能优化研究-2026-12-27.md` |
| 近场修复报告（参照） | `C:\Users\Yue\Documents\Hyper-IOS\docs\gemini-近场干扰修复报告-2026-12-27.md` |

注：用户在消息里另给了 `C:\Users\Yue\Documents\Hyper-IOS\Deepseek提取日志分析报告-20261227-1750.md`，该路径**不存在**，报告实际位于「Deepseek提取日志」目录内，文件名为 `分析报告-20261227-1750.md`。以本表为准。

## 二、主 Agent 预检数据（供校验，非结论）

- 时间覆盖：17:49:40–17:50:40，连续 60 秒，无断连缺口（对比上一轮 1715 日志的 `InvalidHostID` 断连，本轮数据完整）。
- 每分钟行数：17:49 5,250 行；17:50 19,197 行。
- 进程分布 Top：Weather 14,154；SpringBoard 3,682；symptomsd 2,594；backboardd 442；runningboardd 350；wifid 320；reard 204；chronod 202。
- 关键词：`Error` 14,196；`Missing reflection` 10,368；`Global Constant Buffer` 1,036；`nil IOGPU` 1；`HakiosGPU` 8；`jetsam` 18（均为 "is not RunningBoard jetsam managed" 声明行，非杀进程）；`flush` 2；`thermal` 2；`A2DP` 0。
- 无 `EXC_*` / `SIGKILL` / kernel panic；Weather(pid 1094) 全程存活。

## 三、DeepSeek 报告结论摘要与待校验问题

报告主结论：天气 app 的 Metal VFX 管线缺 reflection 元数据（10,368 条/60 s ≈ 173 条/秒）与 Global Constant Buffer（1,036 条），对应界面闪烁/花屏；`runningboardd` 一条 `setGPURole:pid: failed due to nil IOGPU device ref`（行 4387）；内核 `HakiosGPU` 提交链正常（buffer 64→96 MB 缓涨，847/704/706/705 submissions per 5 s）；`symptomsd` 2,468 条 `Unexpected extended item` 噪声；`SpringBoard(CoreBrightness)` 31 条 unknown notification；Weather 读 `PublicEffectiveUserSettings.plist` 失败 14 条。建议补 Metal reflection、注册 IOGPU nub、重抓文件 app、对齐闪退时刻。

**请逐条校验并回答**：
1. 10,368 条 `Missing reflection` 是否真的是本项目自定义 Metal/兼容层（`components/metal/`、HakiosGPU 对应的用户态实现）导致的**能力缺失**，还是 iOS 27 天气 app 本身在该环境下的**已知降级路径**（例如 reflection 由 `MTLRenderPipelineReflection` 在编译期生成，本项目的 AIR/Mesa 路径是否根本没实现 `newRenderPipelineStateWithReflection` 相关接口）？请到源码里找具体实现与缺口位置，给出文件/行号。
2. `nil IOGPU device ref` 与 `Missing reflection` 是否**同一根因**（IOGPU nub / IOKit 服务未注册），还是两个独立问题？上一轮性能研究里列为「第三档：IOGPU stub」的问题，本轮日志是否提供了足以提升优先级的直接证据？
3. 界面闪烁/花屏与「10,368 条 Error」之间的因果链：报告写的是「直接对应」，但日志里是否有渲染结果异常的直接证据（如 `cannot add handler to 0 from 0 - dropping`、QuartzCore 报错、帧提交失败、CA 事务异常）？严格区分**直接证据**与**推测**。
4. `symptomsd` 2,468 行日志风暴与上一轮 4,978 行是同一 `ntstat` 空扩展项问题吗？本轮是否影响性能（给出时间分布与峰值行/秒，与 HakiosGPU 提交周期、Weather 报错峰值做时间对齐）。
5. DeepSeek 的「修复建议 1/2」落到本项目代码上分别要改哪些文件？评估难度、风险与是否属于内核补丁层（涉及 `ntstat.c` / IOGPU stub 的只写方案，不改码）。
6. 报告遗漏项：本窗口内 `reard` 204 行、`chronod` 202 行、`SpringBoard(CoreBrightness)` 31 行是否有值得注意的异常？有没有与 79b5497 / ec179ed 改动相关的新日志（`[eb-sb]` / `[eb-app]` / `edgeback: return_home` / `bt_scan` / `TH_GUARD`）？**没有就明确写没有**，不要编造。
7. 与上一轮结论合并：本轮在 17:49–17:50 已刷入 `ec179ed` 之前还是之后？（结合用户表述判断）蓝牙 `A2DP packet flushed` 本轮 0–2 条是否可视为近场修复生效的证据，注意日志窗口内是否真的在播放音乐（reard 的 MediaRemote 行显示网易云 `<Playing>`）。

## 四、新增功能需求：背屏亮屏增加朝向判断

用户原话：「背屏亮屏增加个判断，正面朝上是背屏全黑，正面朝下时背屏才亮」。

物理语义：手机**正面朝上**（主屏朝上、背屏朝下贴桌面）→ 背屏全黑；手机**正面朝下**（主屏贴桌面、背屏朝上可见）→ 背屏才允许点亮。

### 4.1 现有代码链路（主 Agent 已定位）

- 朝向来源：`ios-hyper/drivers/board/imu.c`，`hw.sensors.orientation`（sysctl 在 `imu.c:768`），值为 `UIDeviceOrientation`：`ORIENT_UNKNOWN=0 / PORTRAIT=1 / PORTRAIT_UPSIDE_DOWN=2 / LANDSCAPE_LEFT=3 / LANDSCAPE_RIGHT=4 / FACE_UP=5 / FACE_DOWN=6`（`drivers/board/orientation_core.h`）。加速度计 104 Hz、每 100 ms 采样，`orient_update()` 有 `ORIENT_FLAT_PULL=574`、`ORIENT_FLAT_HOLD=60`、`ORIENT_MARGIN=180`、`ORIENT_LP_SHIFT=3` 的死区/滞回防抖，`imu.c:879` 每次变化会 `say("imu: %s ...")`。
  - 关键前置：`sensors=N` boot-arg 决定是否启用 IMU（`drivers.c:223` `hakios_imu_init()`）；`orientation_hid=0` 只影响是否给 Darwin，`hw.sensors.orientation` 仍更新。需确认当前 boot cmdline 是否启用 sensors。
- 内核背屏总闸：`ios-hyper/drivers/board/rear.c`
  - `rear_power_wanted` / `rear_brightness_wanted` / `rear_mirror_wanted`（`rear.c:99/114`），sysctl `kern.hakios.rear_power`、`rear_brightness`、`rear_mirror`（`rear.c:105-124`），`sysctl_rear_int` 写后 `thread_wakeup(&rear_event)`（`rear.c:127-137`）。
  - **`rear_thread()`（`rear.c:342-372`）是唯一总闸**：`want_power = rear_power_wanted != 0 || rear_mirror_wanted > 0`；变化时 `rear_panel_on(want_bright)` / `rear_panel_off()`（DCS 0x29 / 0x28 + 0x10/0x11，`rear.c:277-302`）；线程 1 s 超时兜底轮询。
  - 启动时 `rear_panel_off()`（`rear.c:455` 附近），`rear_test=1` 会强制点亮；`rear_mirror` 可由 boot-arg 直接置位（`rear.c:465-472`），**这条路径会绕过 `rear_power_wanted`**。
- 用户态：`ios-hyper/components/rear/reard.m`
  - `hw_set_power(bool on)` → `set_sysctl("kern.hakios.rear_power", v)`（`reard.m:208`）；`hw_set_brightness()` → `kern.hakios.rear_brightness`（`:209-211`）。
  - `compute_target_brightness(front_on, now, aod, snap)` 跟随 `hw.backlight.shown` / `hw.backlight.als` / `hw.sensors.lux`（`:215-283`）；`is_front_on()` 读 `hw.backlight.power`（`:2576`）。
  - 唤醒状态机：`rear_awake_until`、`rear_auto_asleep`、`wake:` 日志（`:2561-2576`）、`Playback started: wake rear screen`（`:3195`）、`hw_set_power` 的调用点需你自己通读确认。
  - 控制中心按钮：`components/rear/sb_rear.c` / `rear_module.m`，`kernel_has_rear()` 以 `kern.hakios.rear_power` 是否存在判断（`sb_rear.c:100` 附近）。

### 4.2 必须回答的设计问题

1. **门控放在哪一层**：内核 `rear_thread()` 的 `want_power` 计算（能覆盖 `reard`、控制中心、`rear_mirror`、boot-arg 全部路径，最可靠）vs 用户态 `reard.m` 的 `hw_set_power()`（改动小但被 mirror 路径绕过）。给出推荐并说明取舍，必要时可两层配合。
2. **其他朝向的行为**：「正面朝下时背屏才亮」严格解读为仅 `ORIENT_FACE_DOWN=6` 允许亮、其余全黑；但 `ORIENT_UNKNOWN=0`（IMU 未启用/未定）与 portrait/landscape（拿在手里、竖放）如何处理？建议做成**可配置开关**（boot-arg `rear_face_gate=` 或 sysctl `kern.hakios.rear_face_gate`）并给出默认值与理由，避免把用户现有背屏体验一刀切砍掉。
3. **失败安全**：`sensors` 未启用、`hw.sensors.orientation` 恒为 0、IMU 芯片丢失时，是默认保持现状还是默认黑屏？给出与 `orientation_hid=0` 的关系。
4. **防抖与滞回**：直接复用 `orientation_core.h` 已有滞回，还是新增时间防抖（例如连续 N 次/稳定 X ms 才切换），避免翻身瞬间背屏闪一下。给出具体参数与依据。
5. **与亮度/绘制的协同**：gate 关闭时是否只 `rear_panel_off()`，还是同时暂停 `reard` 的画面绘制与 `rear_mirror` 的帧拷贝以省电/省 GPU？注意 gate 打开/关闭时 `rear_mirror_gen` 与首帧 clearing 的一致性（`rear.c:132-135`）。
6. **可观测性**：新增 `rear: face gate: ...`（`say()`）之类的日志点，说明实机验证时应在 syslog 里看到什么。
7. **落地清单**：给出下一轮可直接执行的改动清单——精确到文件、函数、行号区间、新增变量名/默认值、需要同步 WSL 的文件列表、构建阶段（是否只需 `ONLY=kernel`/`small`，还是要全链）、实机验证步骤与预期日志。本轮**只写清单不改码**。

## 五、交付要求

1. 报告结构：① 结论摘要（分「DeepSeek 日志分析」「背屏朝向门控设计」「与上一轮结论的合并」三部分）② 逐项证据 ③ 改动/落地清单 ④ 风险、歧义与待确认项 ⑤ 实机验证方法。
2. 每条结论附**时间戳 / 行号 / 原文片段**（日志）或**文件:行号**（源码），严格区分「直接证据」与「推测」，推测标注置信度（高/中/低）与验证方法。
3. 不得把「日志里没有」当作「问题不存在」；不得夸大数据；用户给的报告路径不存在这件事按 §一 说明即可，不必展开。
4. 完成后写入回执 `ask_gemini_<taskId>.detail.md` 与 `.done.md`，并回复「已完成 <taskId>」。
