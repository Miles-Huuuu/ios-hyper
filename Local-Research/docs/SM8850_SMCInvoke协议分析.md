# SM8850（`popsicle`）QTEE / SMCInvoke 协议分析（Stage 2b 离线实锤）

> **日期**：2026-12-28  
> **数据来源**：离线拆解与反汇编（`aarch64-linux-gnu-objdump`）真机只读提取的 `vendor_boot_a.img`（v4 LZ4 legacy ramdisk → `qcom-scm.ko`、`si_core_module.ko`、`smcinvoke_dlkm.ko`、`qseecom_proxy.ko`）、`libminkdescriptor.so`、`qseecomd`、`librpmb.so`、`libdrmfs.so`、`libdrmtime.so`、`libgpt.so`、`libqisl.so`。  
> **合规声明**：本文仅记录接口协议、SMC 调用号与结构体参数，**不含任何厂商二进制、固件镜像、个人指纹模板、完整校准载荷或硬件 UID**。

---

## 一、核心结论（重大利好）

1. **SM8850（`popsicle`）与 SM8750（`k90-annibale`）的底层 TrustZone SMCInvoke + ShmBridge 调用号 100% 逐字节一致！**
   - 虽然 `qcom-scm.ko` 里同时编译了 FF-A 版本（`0x72000608` / `0x72000609`），但 `si_core_module.ko` **仅导入了直接 SMC64 TrustOS 版本**（`qcom_scm_invoke_smc` 与 `qcom_scm_invoke_callback_response`），证实 SM8850 走 **直接 SMC64（`owner = 0x32`）**，不是 FF-A。
   - 这意味着 Stage 2b **完全可以直接复用 `k90-annibale` 的 `annibale_qtee.c` 传输骨架**（只读版，默认拦截一切 RPMB / `persist` 写入！），无需从零手搓 `smcinvoke`。
2. **指纹 TA 层仍然不同**：传输层通用，但上层 TA 依旧是 **`gfus_v1`**（`goodix_us2` / `QTech` / `cali_data_0.so` / `QSEECom_send_modified_cmd` 64 B 信封），不能套用 K90 的高通 Ontario 命令集。
3. **当前镜像核查提示**：`out/boot_b-avb.img`（`3ce5ea31...`，`4ca339b`）仍包含 `drivers/board/fp_goodix_us2.h` 和 `synaptics.c` 中的 `fod_probe=1`；但 `drivers/board/drivers.c` 中的 `smci_probe=1` 已在 `658f2da`（对齐作者仓 `drivers.c`）时被移除，后续如需实机测 `smci_probe` 需从提交 `9a79d9a` 补回。

---

## 二、SM8850 精确 SCM 调用表（反汇编自 `qcom-scm.ko`）

| 函数名（`qcom-scm.ko`） | Owner | Svc | Cmd | 完整 SMC64 号 | `arginfo` | 说明 |
| :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| `qcom_scm_enable_shm_bridge` | `0x02` (SiP) | `0x0c` | `0x1c` | **`0x42000c1c`** | `0x0` | 启用 ShmBridge |
| `qcom_scm_delete_shm_bridge` | `0x02` (SiP) | `0x0c` | `0x1d` | **`0x42000c1d`** | `0x1` | 删除 ShmBridge（1 个 VAL） |
| `qcom_scm_create_shm_bridge` / `qcom_scm_shm_bridge_create` | `0x02` (SiP) | `0x0c` | `0x1e` | **`0x42000c1e`** | `0x4` | 创建 ShmBridge（4 个 VAL） |
| `qcom_scm_register_qsee_log_buf` | `0x32` (TOS) | `0x01` | `0x06` | **`0x72000106`** | `0x22` | 注册 TZ 日志缓冲（RW, VAL） |
| `qcom_scm_invoke_smc_legacy` | `0x32` (TOS) | `0x06` | `0x00` | **`0x72000600`** | `0x224` | 旧版 SMCInvoke |
| `qcom_scm_invoke_callback_response` | `0x32` (TOS) | `0x06` | `0x01` | **`0x72000601`** | `0x22` | 回调响应（RW, VAL） |
| `qcom_scm_invoke_smc` | `0x32` (TOS) | `0x06` | `0x02` | **`0x72000602`** | `0x224` | **主通道**（4 参数：RW, VAL, RW, VAL） |
| `qcom_scm_invoke_ack_doorbell` | `0x32` (TOS) | `0x06` | `0x06` | **`0x72000606`** | `0x2` | Doorbell ACK（备用） |
| `scm_get_wq_ctx` | `0x02` (SiP) | `0x24` | `0x03` | **`0x42002403` / `0xc2002403`** | `0x0` | TrustZone waitq 查询（与 `k90-annibale` 一致） |
| `qcom_scm_invoke_smc_ffa` | `0x32` (TOS) | `0x06` | `0x08` | `0x72000608` | `0x4` | *`si_core_module.ko` 未调用* |
| `qcom_scm_invoke_callback_response_ffa` | `0x32` (TOS) | `0x06` | `0x09` | `0x72000609` | `0x3` | *`si_core_module.ko` 未调用* |

> **与 `k90-annibale` `annibale_qtee.c` 对照**：`0x42000c1c`、`0x42000c1e`、`0x72000600`、`0x72000601`、`0x72000602`、`0x224`、`0x22` **全部完全一致**！

---

## 三、`smcinvoke_dlkm.ko` 与 `si_core_module.ko` 核心发现

- **设备节点**：无 `/dev/qseecom`，唯一用户态入口为 `/dev/smcinvoke`（`501, 0`）+ `/dev/dma_heap/qcom,qseecom` / `qcom,qseecom-ta`。
- **DT `compatible`**：`qcom,si-core`、`qcom,mem-object`。
- **关键 UID**：`smcinvoke_dlkm.ko` `.rodata+0xe68` 导出 **`CQSEEComCompatAppLoader_UID = 0x7a`（`122`）**，供内核或兼容层直接加载 `QSEECom` 风格 TA（如 `gfus_v1`）。
- **核心导出链路**：
  - `si_core_get_client_env` → `si_core_client_env_open(env, uid, &obj)`（`si_object_do_invoke`）
  - `__qseecom_start_app` / `__qseecom_send_command` / `__qseecom_shutdown_app` / `__qseecom_process_listener_from_smcinvoke`
- **常用 Listener 服务（`qseecomd`）**：
  - `librpmb.so`（`rpmb_init_service`）：*Stage 2–3 默认全部拒绝写入！*
  - `libdrmfs.so`（文件系统 listener）
  - `libdrmtime.so`（时间 listener，提供 `get_utc_seconds` / `get_time_ms`）
  - `libgpt.so`（`gpt_init_service`）、`libops.so`、`libqisl.so`、`libspl.so`、`libGPreqcancel.so`
- **用户态 MINK 库（`libminkdescriptor.so`）**：
  - 入口：`TZCom_getRootEnvObject`、`TZCom_getClientEnvObject`、`TZCom_getClientEnvObjectWithCreds`、`TZCom_getFdObject`、`MinkDescriptor_getRootEnv`
  - 回调线程：`MinkCBContext::marshalRequestIn` / `marshalResponseOut` / `worker2`

---

## 四、Stage 2a/2b 离线代码落地（2026-12-28，未入新镜像 / 待真机验证）

- **Stage 2a 补回**：已在 `ios-hyper/drivers/board/drivers.c` 补回默认关闭、绝对只读 `smci_probe=1`（来自 `9a79d9a`），并追加 `SHM_DELETE (0x42000c1d)`、`WAITQ_GET (0x42002403)`、`INVOKE_ACK_DB (0x72000606)`。
- **Stage 2b 只读骨架**：
  - `ios-hyper/drivers/board/qtee_sm8850_core.h`：经反汇编实锤的 SMC64/waitq/ShmBridge 常量与打包、`gfus_v1` 64 B `QSEECom_send_modified_cmd` 信封编解码、只读 TIME (`0x302..0x306`) + 硬拦截 RPMB/FS/GPFS Listener 策略、防重叠 ELF64 分片 MBN 测量与拼装。
  - **重要避坑发现**：真机 `gfus_v1.mdt`（9 个 program header，总跨度 **`0xbe11c8`** ≈ 11.88 MiB）中 `b05`（`PT_DYNAMIC`, `0x150 B`）与 `b06`（`PT_LOAD`, `0x319f4 B`）偏移同为 `0xbae000`，`b07`（`PT_GNU_RELRO`, `0x8a0 B`）与 `b03`（`PT_LOAD`, `0x8a0 B`）偏移同为 `0x480000`。拼装器通过 `qtee8_phdr_is_mbn_segment()` 显式跳过 `b05`/`b07`，防止覆盖 `PT_LOAD` 载荷。
  - `ios-hyper/drivers/board/qtee_sm8850.c`（已登记 `include/board/input.h`、`drivers/board/drivers.c`、`kernel/patches/0001-build.patch`）：默认关闭（`gfus_probe=0`），`gfus_probe=1` 验证 ShmBridge + `clientEnv` + 只读 listeners + `UID 0x7a`；`gfus_probe=2` 额外拼装 `/fw/gfus_v1.{mdt,b00..b08}` 调 `loadFromRegion("gfus_v1")` 后立刻 `unload`。**零 RPMB 操作、零 `persist` 写入、不触碰 `pmh0101_l9`。**
  - **宿主机单测（ASan/UBSan + `-Wall -Wextra -Werror`）**：
    - `workbench/qtee_sm8850_test.c --gfus-dir /home/yue/ios-hyper-phone/vendor/firmware_mnt/image`：**`PASS`**（`total=0xbe11c8 loaded=0x15f skipped=0xa0`，`b01`/`b03`/`b06`/`b08` 逐字节校验一致）。
    - `workbench/fp_goodix_us2_test.c`：**`PASS`**（`center=596,1984`）。
    - `kernel/patches/0001-build.patch` hunk 行计数校验通过（`@@ -108,6 +108,100 @@`，实测 `old=6, new=100`）。

## 五、下一步执行路线（严格安全边界）

1. **下次同步 WSL 重编时验证（低风险，默认关闭）**：
   - 将 Windows `ios-hyper` 本次改动（`drivers.c`、`input.h`、`0001-build.patch`、`qtee_sm8850_core.h`、`qtee_sm8850.c`、`qtee_sm8850_test.c`）与 WSL `/home/yue/ios-hyper` 对齐并做全链构建（不覆盖备份）。
   - 真机先传 `smci_probe=1 fod_probe=1` 确认 SM8850 TrustZone 可用调用号与 `S3910` 坐标，再传 `gfus_probe=1`（只测传输层与 `UID 0x7a`）→ `gfus_probe=2`（挂载 `gfus_v1.*` 至 `/fw/` 后测 `loadFromRegion`）。
2. **Stage 3**：只读装载 `cali_data_0.so` + 在 `synaptics.c` 补齐 `mode:1001/1011` FOD 通知完成单次按压采图。
3. **Stage 4–5**：对接 `k90-annibale` 的 `AKS/ACM/bkdm1`/FOD UI（独立存储），最后再评估 SM8850 Rust `onekeymint`。
