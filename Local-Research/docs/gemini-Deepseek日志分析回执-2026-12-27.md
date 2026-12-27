# 任务回执 gm_1798365390876_3c7883

## 总结（≤300字）
已完成只读分析与方案设计（未改源码/未构建/未刷机）：
1. **DeepSeek 日志校验**：`Weather(VFX)` 的 10,368 条 `Missing reflection` 与 1,036 条 `Global Constant Buffer` 确为自定义 Metal 用户态实现缺口（`metal_driver.m:2258-2268` 硬编码 `*reflection = nil`），与 `runningboardd` 1 条 `nil IOGPU device ref`（L4387）为两个独立问题。`HakiosGPU` 内核提交平稳；`symptomsd` 2,469 条噪声峰值 655/s。新补丁标记（`[eb-sb]`/`edgeback`/`bt_scan`/`TH_GUARD`）与 `A2DP`/`packet flushed` 均为 0 条。
2. **背屏朝向门控设计**：推荐在内核 `rear.c:349` `rear_thread()` 总闸接入朝向判定，新增 `rear_face_gate` boot-arg/sysctl（0 关、1 仅 FACE_DOWN 亮、2 仅 FACE_UP 灭），`ORIENT_UNKNOWN=0` 失败安全放行，复用 `orientation_core.h` 滞回并加 400ms 防抖与 `rear: face gate:` 日志。

## 文件清单
- 详细报告：`C:/Users/Yue/.gemini-local-master-hub/receipts/ask_gemini_gm_1798365390876_3c7883.detail.md`
- 核查源码：`ios-hyper/components/metal/src/metal_driver.m`、`ios-hyper/drivers/board/rear.c`、`ios-hyper/drivers/board/imu.c`、`ios-hyper/drivers/board/orientation_core.h`

## 验证结果
- 已通过 Node.js 脚本完成 25,316 行原始 syslog 的全量统计与时间戳对齐（ExitCode 0）。
- 严格遵守只读边界，未对业务源码或 git 仓库做任何写操作。
