# 小米 17 Pro Max（`popsicle` / SM8850）`goodix_us2` / `gfus_v1` 协议逆向表（Stage 1）

> **日期**：2026-12-27  
> **来源**：离线反汇编（`aarch64-linux-gnu-objdump`）真机只读提取的 `libgf_hal.so`（453 KB，未去符号 C++）、`libQSEEComAPI.so`（69 KB）、`mi_fp.ko`、`synaptics_tcm2.ko`、`devcfg_a.img`、`tz_ac_config_a.img`、`tz_qti_config_a.img`、`keymaster_a.img`（10 MiB）与 `popsicle-hyperos.dtb`。  
> **合规声明**：本文仅记录接口协议与结构体偏移，**不含任何厂商二进制、固件镜像、个人指纹模板、校准载荷或硬件 UID**。

---

## 一、总体调用栈（100% 实测证实）

```text
iOS / HyperOS 用户态
  └─ mfp-daemon (AIDL IFingerprint/default)
       ├─ fingerprint.goodix_us2.so (52 KB)
       └─ libgf_hal.so (453 KB, goodix::HalContext / CaEntry / CustomizedDevice / UsSensor / UsAlgo)
            ├─ [控制面] /dev/xiaomi-fp (mi_fp.ko, ioctl magic 'g' = 0x67, Netlink 0x19)
            ├─ [触控面] ITouchFeature -> synaptics_tcm2.ko (S3910, mode:1001/1011, fod_low_attn)
            └─ [安全面] libQSEEComAPI.so (69 KB)
                 └─ libminkdescriptor.so (TZCom_getClientEnvObject / TZCom_getFdObject / CListenerCBO)
                      └─ SM8850 MINK / smcinvoke → TrustZone → gfus_v1 TA (/vendor/firmware_mnt/image)
                           ├─ SPI: TOP_QUP_1_SE_2 (QUP_1S2, SPI XPU Sec / VMIDMT)
                           ├─ 校准: /mnt/vendor/persist/fingerprint/cali_data_0.so (198,048 B, magic 0x0003056c)
                           └─ 认证密钥: SM8850 Rust kmr-common / onekeymint v0.3.21 (非 C keymaster64)
```

---

## 二、TA 加载参数：`goodix::initCustomizedParams`（`0x37d60`）

通过反汇编 `mov` / `movk` 立即数直接证实（`QseeParams` 结构，总计分配 `0x330 = 816 B` 上下文，`+0x20` 为 `QseeParams`）：

| 偏移（相对 `QseeParams`） | 字段 | 实测值 / 含义 |
| :--- | :--- | :--- |
| `+0x000` | `char ta_name[...]` | **`"gfus_v1"`**（内联写入：`0x6667` + `0x7375` + `0x5f73` + `0x3176`） |
| `+0x100` | `const char **ta_path_list` | 指向 `goodix::TA_PATH_LIST`（`["/vendor/firmware_mnt/image", NULL]`） |
| `+0x108` | `uint32_t ta_path_count` | **`1`** |
| `+0x10c` | `char km_ta_name[...]` | **`"keymaster64"`**（Goodix 遗留硬编码；*SM8850 实际运行 Rust `onekeymint`*） |
| `+0x20c` | `char fw_dir[...]` | **`"/vendor/firmware_mnt/image"`** |
| `+0x30c` | `uint8_t flag_30c` | **`1`** |

- **`QSEECom_start_app` 调用（`goodix::CaEntry::startTap`, `0x30a58`）**：
  ```c
  QSEECom_start_app(&ctx->handle, ta_path_list[i], params, 0x1000 /* 4096 B shared buf */);
  ```

---

## 三、`QSEECom_send_modified_cmd` 64 字节信封（`goodix::CaEntry::sendCommand`, `0x30f90`–`0x31258`）

`CaEntry::sendCommand(void *cmd, uint32_t len)` **不使用**普通 `QSEECom_send_cmd`，而是把内层 `gf_cmd` 拷贝进 DMA-buf/ION carveout，再用 **`QSEECom_send_modified_cmd(handle, req, 0x40, resp, 0x40, &ion_fd_info)`** 提交：

```c
/* 64-byte (0x40) QSEECom request/response envelope */
struct gf_qsee_envelope {
    uint32_t reserved_00;     /* +0x00: cleared to 0 before send */
    uint32_t reserved_04;     /* +0x04: cleared to 0 before send */
    uint32_t cmd_len;         /* +0x08: length of inner gf_cmd copied to DMA-buf */
    uint32_t seq;             /* +0x0c: monotonically increasing sequence (ctx+0x08) */
    uint64_t timestamp_ms;    /* +0x10: getLocaltimeInSeconds() * 1000 */
    uint32_t dump_level;      /* +0x18: TaLogDump::getDumpLevel() (adds +0x8000 tail if != 0) */
    uint32_t err;             /* +0x1c: [resp] gf_error (0 = GF_SUCCESS, 1000+ = errors) */
    uint32_t cmd_buf_addr;    /* +0x20: patched by QSEECom with DMA-buf addr (cmd_buf_offset = 0x20) */
    uint32_t reserved_24;     /* +0x24 */
    uint32_t ion_buf_len;     /* +0x28: total DMA-buf allocation length */
    uint8_t  pad[0x40 - 0x2c];
};
```

- **ION/DMA-buf 修饰描述符**（`[sp+0x10]`）：
  - `ifd.data[0].fd` = carveout fd（`[x22+8]`）
  - `ifd.data[0].cmd_buf_offset` = **`0x20`**（回填 `env.cmd_buf_addr`）
- **内层 `gf_cmd` 头部**：
  - `+0x00` (`uint32_t`): `gf_error` / 状态（TA 写回）
  - `+0x04` (`uint32_t`): `target`（`0x3e8 = 1000` 为基础模块；当 `target == 1000` 且 `cmd_id` 命中位掩码 `0x4006` 即 `{1, 2, 14}` 时触发 TA init 路径，`cmd_id == 3` 允许未 init 完成前调用）
  - `+0x08` (`uint32_t`): `cmd_id`
- **常见错误码**（`libgf_hal.so` `.data+0x6c018`）：
  - `0` = `GF_SUCCESS`
  - `1000 (0x3e8)` = `GF_ERROR_BASE`
  - `1001 (0x3e9)` = `GF_ERROR_OUT_OF_MEMORY`
  - `1002 (0x3ea)` = `GF_ERROR_OPEN_TA_FAILED`
  - `1003 (0x3eb)` = `GF_ERROR_MODULE_NOT_INITED`
  - `1004 (0x3ec)` = `GF_ERROR_BAD_PARAMS`
  - `1005 (0x3ed)` = `GF_ERROR_NO_SPACE`
  - `1051 (0x41b)` = TEE/handle not ready（`sendCommand` 早退码）

---

## 四、`/dev/xiaomi-fp` `ioctl` 表（`magic = 'g' = 0x67`）

交叉验证自 `libgf_hal.so` `Device::*` / `CustomizedDevice::*` / `UsDevice::*` 与 `mi_fp.ko` `fp_ioctl`（`0x698`）：

| `ioctl` 数值 | 编码 | `libgf_hal.so` 调用方 | `mi_fp.ko` 对应日志名 |
| :--- | :--- | :--- | :--- |
| `0x80016700` | `_IOR('g', 0, u8)` | `Device::enable` | `FP_IOC_INIT` |
| `0x00006701` | `_IO('g', 1)` | `Device::disable` | `FP_IOC_EXIT` |
| `0x00006702` | `_IO('g', 2)` | `Device::resetOne` | `FP_IOC_RESET` |
| `0x00006703` | `_IO('g', 3)` | `Device::enableIrqOne` | `FP_IOC_ENABLE_IRQ` |
| `0x00006704` | `_IO('g', 4)` | `Device::disableIrqOne` | `FP_IOC_DISABLE_IRQ` |
| `0x40046705` | `_IOW('g', 5, u32)` | `Device::controlSpiClock(1)` | `FP_IOC_ENABLE_SPI_CLK` |
| `0x00006706` | `_IO('g', 6)` | `Device::controlSpiClock(0)` | `FP_IOC_DISABLE_SPI_CLK` |
| `0x40016707` | `_IOW('g', 7, u8)` | `Device::enablePowerOne` / `CustomizedDevice::enablePowerOne` | `FP_IOC_ENABLE_POWER` |
| `0x40016708` | `_IOW('g', 8, u8)` | `Device::disablePowerOne` / `CustomizedDevice::disablePowerOne` | `FP_IOC_DISABLE_POWER` |
| `0x8001670b` | `_IOR('g', 11, u8)` | `Device::getFirmwareInfo` | `FP_IOC_GET_FW_INFO` |
| `0x0000670c` | `_IO('g', 12)` | `Device::removeOne` | `FP_IOC_REMOVE` |
| `0x00006725` | `_IO('g', 37)` | `CustomizedDevice::requestResource` | `FP_IOC_REQUEST_RESOURCE` |
| `0x00006726` | `_IO('g', 38)` | `CustomizedDevice::releaseResource` | `FP_IOC_RELEASE_RESOURCE` |
| `0x0000672a` | `_IO('g', 42)` | `CustomizedDevice::enablePwmMode` | PWM enable |
| `0x0000672b` | `_IO('g', 43)` | `CustomizedDevice::disablePwmMode` | PWM disable |
| `0x00006766` | `_IOR('g', 102, u8)` | `UsDevice::setResetOutputValue` | reset output |

> ⚠️ 安全提醒：3.3 V 供电轨 `pmh0101_l9` 同时被 `/soc/sdhci@8804000` 共享，在 iOS 驱动中**禁止盲目下电**。

---

## 五、底层 TrustZone 传输层：`libQSEEComAPI.so`

- **已证实 SM8850 不走旧版 `/dev/qseecom` 字符设备**；`libQSEEComAPI.so` 依赖 `libminkdescriptor.so`、`libqcbor.so`、`libdmabufheap.so`：
  - 入口符号：`TZCom_getClientEnvObject`、`TZCom_getFdObject`、`TimedRetryForwarder_new`
  - Listener 回调：`CListenerCBO_open`、`CListenerCBO_receive_req`、`CListenerCBO_send_resp`、`CListenerCBO_modified_resp_set_context`、`CListenerCBO_listener_unregister`
- **对 Stage 2（iOS 内核）的直接含义**：
  - `ios-hyper` 当前 `drivers/board/scm.h` 仅包含 PAS 类 `SMC`（`SCM_PAS_INIT_IMAGE`/`MEM_SETUP`/`AUTH_AND_RESET`/`SHUTDOWN`）。
  - Stage 2 需新增**最小 `smcinvoke` 客户端探针**（先查 `SCM_IS_CALL_AVAILABLE` 确认 SM8850 TrustZone 暴露的 `smcinvoke` 服务号，再尝试只读拉起 `gfus_v1` 并默认拦截全部 RPMB / `persist` 写入）。

---

## 六、Stage 1 完成度与 Stage 2 起步点

- **已完成**：
  - TA 名 `gfus_v1`、目录 `/vendor/firmware_mnt/image`、共享缓冲 `0x1000`
  - 64 B `QSEECom_send_modified_cmd` 信封与 `cmd_buf_offset = 0x20`
  - 全部 16 条 `/dev/xiaomi-fp` `ioctl`（`'g'`）
  - `libQSEEComAPI.so` 基于 MINK/`smcinvoke` + `CListenerCBO`（非 `/dev/qseecom`）
- **Stage 2 最小安全动作（下一步）**：
  - 在 `drivers/board/` 新增默认关闭（`smci_probe=1`，默认 `0`）、**绝对只读（零 TA 启动写入、零 RPMB 操作）**的 `SCM_IS_CALL_AVAILABLE` 服务号探测模块，实机确认 SM8850 TrustZone `smcinvoke` 精确 SCM 调用号与可用性。
