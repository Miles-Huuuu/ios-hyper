# Gemini 项目读取记录（2026-12-27）

> 说明：已通过本地 Gemini Desktop 对项目 `C:\Users\Yue\Documents\Hyper-IOS` 执行只读分析（未修改源码、未执行 git 写操作、未启动构建）。Gemini 尝试通过本地 MCP Hub 落盘完整报告时遇到 `URL-UNREACHABLE / CONNECTION-CLOSED`，因此原报告未自动写盘；下文为 Gemini 对话中输出的核心结论摘要，完整分析见 Gemini Desktop 当前会话。

## Gemini 给出的核心判断

1. **项目架构**：面向 Xiaomi 17 Pro Max（`popsicle` / SM8850）的 iOS 27 + HyperOS 双系统移植，仓库位于 `ios-hyper/`；启动链为 `boot_b → UEFI (SILICIUM_UEFI.fd) → loader.efi → XNU 12377 → DSU system27.apfs`。
2. **本地差异**：相对上游 `melvincarroz/ios-hyper` 有大量本地改动，涵盖充电栈、温控省电、屏下指纹 Stage 0–2a、国区 App Store、`SwitchToIos-v2.6.apk`、`reard v20`、EdgeBack 等。
3. **Git 远程关系与合并风险**：`origin` 为主上游，`lakemonth` 为个人 Fork，`jiuyan` 为 `jiuyan660/ios-hyper`；本地 `main` 与远程存在分叉，需在保留本地实测改动的前提下逐块处理冲突，尤其是 `reard`（本地 v20 vs 远程 v18）、充电/相机驱动与构建脚本。
4. **构建流程**：`ios-hyper-build.sh` 分阶段执行，`step_boot` 的 `CORES=8` 对应内核启动参数 `cpus=8 ufs_native=1 c8=12 ufs_ah8=5000`；编译所需 IPSW、phone pull 与 theos 均位于 WSL `Ubuntu-26.04`。

## 后续处理（本会话已执行）

- 已按上述风险点完成 `jiuyan/main 778e1ef` 合并与 15 处冲突解决，详见 `docs/构建报告-2026-12-27-8核.md`。
