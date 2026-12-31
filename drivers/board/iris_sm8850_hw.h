/*
 * SM8850 (popsicle / canoe / kaanapali) Iris4 / VPU4.0 hardware contract.
 *
 * Phase 0 read-only extraction from:
 *   /home/yue/ios-hyper/build/ios-hyper/phone/uefi/popsicle.dtb
 *   /home/yue/ios-hyper-files/phone/odm/firmware/vpu40_2v_v1.mbn (2,462,860 B)
 *
 * Not wired into the kernel build yet. Do NOT blindly probe registers or touch
 * TZ-owned / secure context banks (vmid 9/10/11). Items marked TBD must be
 * confirmed from HyperOS dmesg / msm_video / upstream qcom-iris vpu4 patches
 * before Phase 1 bring-up.
 */
#ifndef _HAKIOS_IRIS_SM8850_HW_H
#define _HAKIOS_IRIS_SM8850_HW_H

#include <stdint.h>

/* ---- Firmware images extracted from /odm/firmware/ on popsicle ------------ */
/* Verified strings in vpu40_2v_v1.mbn:
 *   Dec: h264Dec, h265Dec, vp9Dec, av1Dec (film grain), apvDec
 *   Enc: venus_venc_codec_h264.c, venus_venc_codec_h265.c, venus_venc_codec_apv.c
 *   Protocol: HFI Gen2 (HFI_CMD_SESSION_SYNC, HFI_PROP_*, HFI_SSR_TYPE_*)
 * TBD: confirm on HyperOS dmesg whether vpu40_2v.mbn or vpu40_2v_v1.mbn loads. */
#define IRIS8_FW_NAME_DEFAULT		"vpu40_2v_v1.mbn"
#define IRIS8_FW_NAME_ALT		"vpu40_2v.mbn"

/* TBD: confirm PAS ID from HyperOS dmesg / qcom_scm (do NOT assume SM8550's 9) */
#define IRIS8_PAS_ID_TBD		0u

/* ---- MMIO regions (popsicle.dtb) ------------------------------------------ */
#define IRIS8_GCC_BASE			0x00100000ULL	/* qcom,canoe-gcc */
#define IRIS8_GCC_SIZE			0x001f4200ULL

#define IRIS8_VIDC_BASE			0x02000000ULL	/* qcom,canoe-vidc-v2 */
#define IRIS8_VIDC_SIZE			0x000f0000ULL

#define IRIS8_VIDEO_CC_BASE		0x020f0000ULL	/* qcom,canoe-videocc-v2 */
#define IRIS8_VIDEO_CC_SIZE		0x00010000ULL

#define IRIS8_APPS_SMMU_BASE		0x15000000ULL	/* qcom,qsmmu-v500 */
#define IRIS8_APPS_SMMU_SIZE		0x00100000ULL

/* ---- Firmware carveout (popsicle.dtb /reserved-memory/video_region) ------- */
#define IRIS8_FW_MEM_BASE		0x9a600000ULL	/* no-map */
#define IRIS8_FW_MEM_SIZE		0x00800000ULL	/* 8 MiB */

/* ---- Interrupt (popsicle.dtb qcom,vidc@2000000) --------------------------- */
#define IRIS8_GIC_SPI			0xaeu		/* SPI 174 (level-high) */
#define IRIS8_GIC_INTID			(32u + IRIS8_GIC_SPI)	/* 206 */
#define IRIS8_IRQ_LEVEL_HIGH		4u

/* ---- Power-domain indices in video_cc@20f0000 (popsicle.dtb) -------------- */
#define IRIS8_PD_APV			0u		/* 'apv' */
#define IRIS8_PD_VCODEC			1u		/* 'vcodec' */
#define IRIS8_PD_VPP1			2u		/* 'vpp1' */
#define IRIS8_PD_VPP0			3u		/* 'vpp0' */
#define IRIS8_PD_IRIS_CTL		4u		/* 'iris-ctl' */

/* ---- Clock IDs (popsicle.dtb) --------------------------------------------- */
/* Under GCC (0x00100000): */
#define IRIS8_GCC_CLK_VIDEO_AXI0	0xb9u
#define IRIS8_GCC_CLK_VIDEO_AXI1	0xbau
/* Under VIDEO_CC (0x020f0000): */
#define IRIS8_VCC_CLK_MVS0		0x02u
#define IRIS8_VCC_CLK_MVS0_SRC		0x03u
#define IRIS8_VCC_CLK_MVS0_FREERUN	0x04u
#define IRIS8_VCC_CLK_MVS0_VPP0		0x06u
#define IRIS8_VCC_CLK_MVS0_VPP1		0x08u
#define IRIS8_VCC_CLK_MVS0A		0x0au
#define IRIS8_VCC_CLK_MVS0A_SRC		0x0bu
#define IRIS8_VCC_CLK_MVS0B		0x0du
#define IRIS8_VCC_CLK_MVS0B_SRC		0x0eu
#define IRIS8_VCC_CLK_MVS0C		0x10u
#define IRIS8_VCC_CLK_MVS0C_SRC		0x11u
#define IRIS8_VCC_CLK_MVS0C_FREERUN	0x12u

/* ---- Reset IDs (popsicle.dtb) --------------------------------------------- */
#define IRIS8_GCC_RST_VIDEO_AXI0	0x21u
#define IRIS8_GCC_RST_VIDEO_AXI1	0x22u
#define IRIS8_VCC_RST_MVS0_FREERUN	0x07u
#define IRIS8_VCC_RST_MVS0C_FREERUN	0x08u

/* ---- SMMU stream IDs under apps-smmu@15000000 (popsicle.dtb) -------------- */
/* Non-secure context banks (dma-coherent): safe targets for Phase 1-4 */
#define IRIS8_SID_NS_0			0x1940u		/* non_secure_cb */
#define IRIS8_SID_NS_1			0x1a20u		/* non_secure_cb */
#define IRIS8_SID_NS_2			0x1944u		/* non_secure_cb */
#define IRIS8_SID_NS_PIXEL		0x1943u		/* non_secure_pixel_cb */

/* Secure context banks (reference only; DO NOT map/write in HLOS Phase 1-4) */
#define IRIS8_SID_SEC_NON_PIXEL_0	0x1941u		/* vmid 11 */
#define IRIS8_SID_SEC_NON_PIXEL_1	0x1a21u		/* vmid 11 */
#define IRIS8_SID_SEC_PIXEL		0x1945u		/* vmid 10 */
#define IRIS8_SID_SEC_BITSTREAM		0x1946u		/* mask 0x4, vmid 9 */

/* TBD (Phase 0b / qcom-iris kaanapali vpu4 patches):
 * - Exact MMIO register offsets inside VIDEO_CC (GDSC + CBCR + BCR)
 * - Exact MMIO register offsets inside GCC for VIDEO_AXI{0,1}_{CBCR,BCR}
 * - Exact HFI Gen2 wrapper/CPU/AON/QDSP register offsets inside VIDC_BASE
 * - GDSC SW -> HW mode transition sequence (must run AFTER firmware boot)
 */

#endif /* _HAKIOS_IRIS_SM8850_HW_H */
