/* SPDX-License-Identifier: MIT */
/*
 * qtee_sm8850.c -- SM8850 (popsicle) read-only QTEE / SMCInvoke client and
 * CQSEEComCompatAppLoader (UID 0x7a) probe for goodix_us2 / gfus_v1 bring-up.
 *
 * Opt-in via boot-arg:
 *   gfus_probe=0 (default): returns immediately, zero memory allocation, zero SMCs.
 *   gfus_probe=1:           enables ShmBridge, opens root clientEnv, registers
 *                           hard-blocked read-only listeners (RPMB/FS/GPFS) + TIME,
 *                           and checks CQSEEComCompatAppLoader (UID 0x7a).
 *   gfus_probe=2:           same as 1, plus assembles /fw/gfus_v1.{mdt,b00..b08} (or
 *                           RAM-disk fw/gfus_v1.*) into a ShmBridge region, calls
 *                           loadFromRegion("gfus_v1"), prints handle, and cleanly
 *                           unloads it. ZERO RPMB ops, ZERO /persist writes.
 *   gfus_vdd33=1:           opt-in 3.3 V L9B_E0 (pmh0101_l9) power-on via SM8850 RSC v3.
 */
#include <kern/clock.h>
#include <kern/kalloc.h>
#include <kern/locks.h>
#include <kern/thread.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <mach/vm_param.h>
#include <pexpert/pexpert.h>
#include <sys/errno.h>
#include <sys/kauth.h>
#include <sys/param.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#include <sys/systm.h>
#include <sys/uio.h>
#include <sys/vnode.h>
#include <sys/vnode_internal.h>
#include <vm/memory_types.h>
#include <vm/vm_kern.h>
#include <vm/vm_kern_xnu.h>

#include "board.h"
#include "cmd_db.h"
#include "fp_goodix_us2.h"
#include "kernel.h"
#include "log.h"
#include "qtee_sm8850_core.h"

/* Persistent in-kernel fingerprint log buffer exposed via kern.hakios.gfus_log
 * so iOS Settings > Xiaomi > Diagnostics can extract complete probe output
 * even after dmesg rotates or without /var/jb/sbin/dmesg. */
#define QTEE8_FP_LOG_CAP 16384u
static char qtee8_fp_log[QTEE8_FP_LOG_CAP];
static uint32_t qtee8_fp_log_len;
static volatile uint32_t qtee8_fp_log_lock;

static void qtee8_fp_say(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void
qtee8_fp_say(const char *fmt, ...)
{
	char line[384];
	va_list ap;

	va_start(ap, fmt);
	int n = vsnprintf(line, sizeof(line), fmt, ap);
	va_end(ap);
	if (n > 0) {
		uint32_t copy = (uint32_t)(n < (int)(sizeof(line) - 1) ? n : (int)(sizeof(line) - 1));
		while (__sync_lock_test_and_set(&qtee8_fp_log_lock, 1u) != 0u) {
			__asm__ volatile ("yield" ::: "memory");
		}
		if (qtee8_fp_log_len + copy < QTEE8_FP_LOG_CAP) {
			memcpy(qtee8_fp_log + qtee8_fp_log_len, line, copy);
			qtee8_fp_log_len += copy;
			qtee8_fp_log[qtee8_fp_log_len] = '\0';
		} else if (qtee8_fp_log_len < QTEE8_FP_LOG_CAP - 1u) {
			uint32_t rem = (QTEE8_FP_LOG_CAP - 1u) - qtee8_fp_log_len;
			memcpy(qtee8_fp_log + qtee8_fp_log_len, line, rem);
			qtee8_fp_log_len += rem;
			qtee8_fp_log[qtee8_fp_log_len] = '\0';
		}
		__sync_lock_release(&qtee8_fp_log_lock);
		hakios_say("%s", line);
	}
}

#define hakios_say(...) qtee8_fp_say(__VA_ARGS__)

extern lck_mtx_t hakios_rsc_lock;

extern const uint8_t *hakios_image_file(const char *dir, const char *name,
    uint64_t *size, int *disk_out);
extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);

/*
 * Read-only SM8850 fingerprint TLMM/GCC snapshot.
 * - NEVER touch XPU-protected 0xa88000 (TOP_QUP_1_SE_2).
 * - NEVER read gpio40..43 (0x28..0x2b): popsicle-hyperos.dtb /soc/pinctrl@f000000
 *   lists them in qcom,gpios-reserved (TZ/XPU-owned; reading resets the SoC).
 * - Map only single 4 KB pages (avoids permanent 1 MB + 704 KB io_map pressure).
 * - Note: QTEE8_GCC_CBCR_SE0 (0x18004) is QUP1 SE0 (IR), NOT fingerprint SE2.
 */
#define QTEE8_TLMM_PHYS         0x0f100000UL
#define QTEE8_GCC_PHYS          0x00100000UL
#define QTEE8_GCC_QUP1_VOTE     0x52008UL
#define QTEE8_GCC_CBCR_M_AXI    0x23140UL
#define QTEE8_GCC_CBCR_S_AHB    0x23144UL
#define QTEE8_GCC_CBCR_CORE     0x23148UL
#define QTEE8_GCC_CBCR_CORE_2X  0x2315cUL
#define QTEE8_GCC_CBCR_SE0      0x18004UL

static vm_offset_t qtee8_fp_pin_page[4];
static int qtee8_fp_vdd18_opt;
static int qtee8_fp_vdd33_opt;

/* SM8850 RPMh VRM constants (RSC v3 layout, verified in camera_sm8850.c & pcie.c).
 * DTB: /soc/xiaomi_fingerprint fp_3v3_vreg-supply -> regulator-pmh0101-l9 (L9B_E0, fixed 3300 mV, HPM).
 * /soc/sdhci@8804000 is status='disabled'; /soc/xiaomi_fingerprint is the sole active HW consumer. */
#define QTEE8_CMD_DB_PHYS       0x81c60000UL
#define QTEE8_CMD_DB_SIZE       0x20000UL
#define QTEE8_RSC_PHYS          0x18920000UL
#define QTEE8_RSC_SIZE          0x10000UL
#define QTEE8_TCS_OFF           0xd00UL
#define QTEE8_TCS_IRQ_ENABLE    0x00UL
#define QTEE8_TCS_IRQ_STATUS    0x04UL
#define QTEE8_TCS_IRQ_CLEAR     0x08UL
#define QTEE8_TCS_WAIT_COMP     0x20UL
#define QTEE8_TCS_CONTROL       0x24UL
#define QTEE8_TCS_CTRL_ENABLE   (1u << 16)
#define QTEE8_TCS_CTRL_TRIGGER  (1u << 24)
#define QTEE8_TCS_STATUS        0x28UL
#define QTEE8_TCS_CMD_ENABLE    0x2cUL
#define QTEE8_TCS_CMD_MSGID(n)  (0x34UL + 24UL * (n))
#define QTEE8_TCS_CMD_ADDR(n)   (0x38UL + 24UL * (n))
#define QTEE8_TCS_CMD_DATA(n)   (0x3cUL + 24UL * (n))
#define QTEE8_MSGID_WR4_RESP    (0x10008u | 0x100u)
#define QTEE8_VRM_VOLTAGE       0u
#define QTEE8_VRM_ENABLE        4u
#define QTEE8_VRM_MODE          8u
#define QTEE8_VRM_MODE_LDO_HPM  7u

static inline uint32_t
qtee8_mmio_rd(vm_offset_t addr)
{
	return *(volatile uint32_t *)addr;
}

static inline void
qtee8_mmio_wr(vm_offset_t addr, uint32_t val)
{
	*(volatile uint32_t *)addr = val;
	__asm__ volatile("dsb sy" ::: "memory");
}

static bool
qtee8_rpmh_write(vm_offset_t rsc, const uint32_t *address, const uint32_t *data, unsigned count)
{
	vm_offset_t tcs = rsc + QTEE8_TCS_OFF;
	uint32_t irq_enable;
	bool done = false;

	if (count == 0 || count > 3u) {
		return false;
	}
	lck_mtx_lock(&hakios_rsc_lock);
	irq_enable = qtee8_mmio_rd(tcs + QTEE8_TCS_IRQ_ENABLE);
	for (int i = 0; qtee8_mmio_rd(tcs + QTEE8_TCS_STATUS) == 0; i++) {
		if (i > 2000) {
			lck_mtx_unlock(&hakios_rsc_lock);
			hakios_say("qtee8: fp_vdd33: RPMh TCS stays busy\n");
			return false;
		}
		delay_for_interval(100, NSEC_PER_USEC);
	}
	qtee8_mmio_wr(tcs + QTEE8_TCS_CONTROL,
	    qtee8_mmio_rd(tcs + QTEE8_TCS_CONTROL) & ~(QTEE8_TCS_CTRL_TRIGGER | QTEE8_TCS_CTRL_ENABLE));
	qtee8_mmio_wr(tcs + QTEE8_TCS_IRQ_CLEAR, 1u);
	for (unsigned i = 0; i < count; i++) {
		qtee8_mmio_wr(tcs + QTEE8_TCS_CMD_MSGID(i), QTEE8_MSGID_WR4_RESP);
		qtee8_mmio_wr(tcs + QTEE8_TCS_CMD_ADDR(i), address[i]);
		qtee8_mmio_wr(tcs + QTEE8_TCS_CMD_DATA(i), data[i]);
	}
	qtee8_mmio_wr(tcs + QTEE8_TCS_WAIT_COMP, (1u << count) - 1u);
	qtee8_mmio_wr(tcs + QTEE8_TCS_CMD_ENABLE, (1u << count) - 1u);
	qtee8_mmio_wr(tcs + QTEE8_TCS_IRQ_ENABLE, irq_enable | 1u);
	qtee8_mmio_wr(tcs + QTEE8_TCS_CONTROL, QTEE8_TCS_CTRL_ENABLE);
	qtee8_mmio_wr(tcs + QTEE8_TCS_CONTROL, QTEE8_TCS_CTRL_ENABLE | QTEE8_TCS_CTRL_TRIGGER);
	for (int i = 0; i < 2000 && !done; i++) {
		done = (qtee8_mmio_rd(tcs + QTEE8_TCS_IRQ_STATUS) & 1u) != 0;
		if (!done) {
			delay_for_interval(100, NSEC_PER_USEC);
		}
	}
	qtee8_mmio_wr(tcs + QTEE8_TCS_CONTROL,
	    qtee8_mmio_rd(tcs + QTEE8_TCS_CONTROL) & ~(QTEE8_TCS_CTRL_TRIGGER | QTEE8_TCS_CTRL_ENABLE));
	qtee8_mmio_wr(tcs + QTEE8_TCS_CMD_ENABLE, 0u);
	qtee8_mmio_wr(tcs + QTEE8_TCS_WAIT_COMP, 0u);
	qtee8_mmio_wr(tcs + QTEE8_TCS_IRQ_CLEAR, 1u);
	qtee8_mmio_wr(tcs + QTEE8_TCS_IRQ_ENABLE, irq_enable);
	lck_mtx_unlock(&hakios_rsc_lock);
	if (!done) {
		hakios_say("qtee8: fp_vdd33: RPMh no answer\n");
	}
	return done;
}

static bool
qtee8_fp_vdd33_set(bool on)
{
	static vm_offset_t cmd_db_va, rsc_va;
	static uint32_t l9b_addr;
	uint32_t addr[3], data[3];
	unsigned n = 0;

	if (!cmd_db_va) {
		cmd_db_va = ml_io_map(QTEE8_CMD_DB_PHYS, QTEE8_CMD_DB_SIZE);
	}
	if (!rsc_va) {
		rsc_va = ml_io_map(QTEE8_RSC_PHYS, QTEE8_RSC_SIZE);
	}
	if (!cmd_db_va || !rsc_va) {
		hakios_say("qtee8: fp_vdd33: map failed (cmd_db=%#lx rsc=%#lx)\n",
		    (unsigned long)cmd_db_va, (unsigned long)rsc_va);
		return false;
	}
	if (l9b_addr == 0) {
		const struct cmd_db_header *db = (const struct cmd_db_header *)cmd_db_va;
		l9b_addr = hakios_cmd_db_address(db, QTEE8_CMD_DB_SIZE, "L9B_E0");
		if (l9b_addr == 0) {
			hakios_say("qtee8: fp_vdd33: L9B_E0 not found in cmd_db\n");
			return false;
		}
	}
	if (on) {
		addr[n] = l9b_addr + QTEE8_VRM_VOLTAGE;
		data[n++] = 3300u;
		addr[n] = l9b_addr + QTEE8_VRM_MODE;
		data[n++] = QTEE8_VRM_MODE_LDO_HPM;
	}
	addr[n] = l9b_addr + QTEE8_VRM_ENABLE;
	data[n++] = on ? 1u : 0u;
	bool ok = qtee8_rpmh_write(rsc_va, addr, data, n);
	hakios_say("qtee8: fp_vdd33: L9B_E0 (%#x) %s ok=%d\n",
	    l9b_addr, on ? "3300mV HPM ON" : "OFF", ok ? 1 : 0);
	if (on && ok) {
		IOSleep(5);
	}
	return ok;
}

static void
qtee8_fp_map_pages(void)
{
	static const unsigned pins[] = { 56, 78, 79, 99 };
	for (size_t i = 0; i < sizeof(pins) / sizeof(pins[0]); i++) {
		if (!qtee8_fp_pin_page[i]) {
			qtee8_fp_pin_page[i] = ml_io_map(QTEE8_TLMM_PHYS + 0x1000UL * pins[i], 0x1000UL);
		}
	}
}

static bool
qtee8_fp_vdd18_enable(uint32_t *saved_cfg, uint32_t *saved_io)
{
	qtee8_fp_map_pages();
	if (!qtee8_fp_pin_page[0]) {
		hakios_say("qtee8: fp_vdd18: ml_io_map(gpio56) failed\n");
		return false;
	}
	uint32_t cfg = *(volatile uint32_t *)(qtee8_fp_pin_page[0]);
	uint32_t io  = *(volatile uint32_t *)(qtee8_fp_pin_page[0] + 4UL);
	*saved_cfg = cfg;
	*saved_io = io;
	/* Active-high dedicated 1.8 V rail (DT: /soc/fingerprint_1v8_vdd, gpio56). Set OUT high before OE. */
	uint32_t egpio = (cfg & (1u << 11)) ? (1u << 12) : 0u;
	*(volatile uint32_t *)(qtee8_fp_pin_page[0] + 4UL) = (1u << 1);
	*(volatile uint32_t *)(qtee8_fp_pin_page[0]) = (1u << 9) | egpio;
	IOSleep(20);
	uint32_t ncfg = *(volatile uint32_t *)(qtee8_fp_pin_page[0]);
	uint32_t nio  = *(volatile uint32_t *)(qtee8_fp_pin_page[0] + 4UL);
	hakios_say("qtee8: fp_vdd18: gpio56 ON (was cfg=%#x io=%#x -> now cfg=%#x io=%#x in=%u out=%u)\n",
	    cfg, io, ncfg, nio, nio & 1u, (nio >> 1) & 1u);
	return true;
}

static void
qtee8_fp_vdd18_restore(uint32_t saved_cfg, uint32_t saved_io)
{
	if (!qtee8_fp_pin_page[0]) {
		return;
	}
	*(volatile uint32_t *)(qtee8_fp_pin_page[0] + 4UL) = saved_io;
	*(volatile uint32_t *)(qtee8_fp_pin_page[0]) = saved_cfg;
	hakios_say("qtee8: fp_vdd18: gpio56 restored (cfg=%#x io=%#x)\n", saved_cfg, saved_io);
}

static void
qtee8_log_fp_hw_state(void)
{
	static const unsigned pins[] = { 56, 78, 79, 99 };
	static vm_offset_t gcc_p18, gcc_p23, gcc_p52;

	qtee8_fp_map_pages();
	hakios_say("qtee8: fp_pin: skip gpio40..43 (qcom,gpios-reserved / TZ-owned)\n");
	for (size_t i = 0; i < sizeof(pins) / sizeof(pins[0]); i++) {
		unsigned p = pins[i];
		if (!qtee8_fp_pin_page[i]) {
			hakios_say("qtee8: fp_pin gpio%u: ml_io_map failed\n", p);
			continue;
		}
		uint32_t cfg = *(volatile uint32_t *)(qtee8_fp_pin_page[i]);
		uint32_t io  = *(volatile uint32_t *)(qtee8_fp_pin_page[i] + 4UL);
		const char *tag = (p == 56) ? "vdd1v8" : (p == 78) ? "intr2" :
		    (p == 79) ? "fdet" : "irq";
		hakios_say("qtee8: fp_pin gpio%u(%s): cfg=%#x(fn=%u drv=%u oe=%u pull=%u) io=%#x(in=%u out=%u)\n",
		    p, tag, cfg, (cfg >> 2) & 0xfu, (((cfg >> 6) & 0x7u) + 1u) * 2u,
		    (cfg >> 9) & 1u, cfg & 3u, io, io & 1u, (io >> 1) & 1u);
	}

	if (!gcc_p18) {
		gcc_p18 = ml_io_map(QTEE8_GCC_PHYS + 0x18000UL, 0x1000UL);
	}
	if (!gcc_p23) {
		gcc_p23 = ml_io_map(QTEE8_GCC_PHYS + 0x23000UL, 0x1000UL);
	}
	if (!gcc_p52) {
		gcc_p52 = ml_io_map(QTEE8_GCC_PHYS + 0x52000UL, 0x1000UL);
	}
	if (gcc_p18 && gcc_p23 && gcc_p52) {
		uint32_t vote   = *(volatile uint32_t *)(gcc_p52 + (QTEE8_GCC_QUP1_VOTE    & 0xfffUL));
		uint32_t v00    = *(volatile uint32_t *)(gcc_p52 + 0x000UL);
		uint32_t v04    = *(volatile uint32_t *)(gcc_p52 + 0x004UL);
		uint32_t v0c    = *(volatile uint32_t *)(gcc_p52 + 0x00cUL);
		uint32_t v10    = *(volatile uint32_t *)(gcc_p52 + 0x010UL);
		uint32_t c_maxi = *(volatile uint32_t *)(gcc_p23 + (QTEE8_GCC_CBCR_M_AXI   & 0xfffUL));
		uint32_t c_sahb = *(volatile uint32_t *)(gcc_p23 + (QTEE8_GCC_CBCR_S_AHB   & 0xfffUL));
		uint32_t c_core = *(volatile uint32_t *)(gcc_p23 + (QTEE8_GCC_CBCR_CORE    & 0xfffUL));
		uint32_t c_2x   = *(volatile uint32_t *)(gcc_p23 + (QTEE8_GCC_CBCR_CORE_2X & 0xfffUL));
		uint32_t c_se0  = *(volatile uint32_t *)(gcc_p18 + (QTEE8_GCC_CBCR_SE0     & 0xfffUL));
		hakios_say("qtee8: fp_gcc: qup1_vote=%#x m_axi=%#x s_ahb=%#x core=%#x core2x=%#x se0=%#x (v00=%#x v04=%#x v0c=%#x v10=%#x)\n",
		    vote, c_maxi, c_sahb, c_core, c_2x, c_se0, v00, v04, v0c, v10);
	} else {
		hakios_say("qtee8: fp_gcc: ml_io_map(GCC pages) failed\n");
	}
}

struct qtee8_shm {
	uint8_t *va;
	uint64_t pa;
	size_t   size;
	uint64_t bridge_handle;
	bool     registered;
};

struct qtee8_listener {
	uint32_t lid;
	const char *name;
	struct qtee8_shm shm;
	uint32_t reg_obj;
	uint32_t cbo_handle;
	uint32_t mem_rgn_handle;
	uint32_t mem_map_handle;
	bool active;
};

struct qtee8_dyn_region {
	bool             used;
	char             fw_base[32];
	uint32_t         arch_type;
	size_t           image_len;
	struct qtee8_shm shm;
	uint32_t         mem_rgn_handle;
	uint32_t         mem_map_handle;
};

struct qtee8_compat_app {
	uint32_t obj;
	uint32_t arch_type;
	uint16_t rgn_slot;
	bool     is_external;
};

static LCK_GRP_DECLARE(qtee8_lck_grp, "hakios-qtee8");
static LCK_MTX_DECLARE(qtee8_lock, &qtee8_lck_grp);

static int qtee8_ready;
static int qtee8_probe_level;
static int qtee8_shm_mode; /* 0=unprobed, 1=hyp-self-owner, 2=hlos-vmid */
static bool qtee8_shm_enabled;
static uint64_t qtee8_invoke_smc_id = QTEE8_SMC_INVOKE;
static uint64_t qtee8_scm_woken[8];

static struct qtee8_shm qtee8_in_shm;
static struct qtee8_shm qtee8_out_shm;
static uint32_t qtee8_client_env;
static uint32_t qtee8_compat_loader;
static struct qtee8_dyn_region qtee8_dyn_regions[QTEE8_COMPAT_MAX_SLOTS];

static struct qtee8_listener qtee8_listeners[QTEE8_NUM_LISTENERS] = {
	{ .lid = QTEE8_LID_RPMB, .name = "rpmb" },
	{ .lid = QTEE8_LID_FS,   .name = "fs"   },
	{ .lid = QTEE8_LID_TIME, .name = "time" },
	{ .lid = QTEE8_LID_GPFS, .name = "gpfs" },
};

static struct qtee8_ro_stats qtee8_stats;
static uint32_t qtee8_last_ta_obj;
static uint32_t qtee8_gf_seq;
static uint32_t qtee8_gf_start_err = 0xffffffffu;
static char qtee8_gfus_summary[512] = "pending";
static int32_t qtee8_gf_start_res = -9999, qtee8_gf_ver_res = -9999, qtee8_gf_spi_res = -9999;
static int32_t qtee8_gf_load_res = -9999;
static int qtee8_gf_load_e = -9999;
static uint32_t qtee8_last_cb_iters;
static uint32_t qtee8_gf_load_cb, qtee8_gf_start_cb;
static uint32_t qtee8_gf_dir_err = 0xffffffffu;
static uint32_t qtee8_gf_dir_cb;
static uint32_t qtee8_gf_dirb_err = 0xffffffffu;
static uint32_t qtee8_gf_dirb_cb;
static uint32_t qtee8_gf_lmask, qtee8_gf_arch;
static uint32_t qtee8_gf_ld_mask, qtee8_gf_sk_mask;
static uint32_t qtee8_gf_lreg;
static int qtee8_gf_ret_e = -9999;
static int32_t qtee8_gf_ret_res = -9999;
static int32_t qtee8_gf_ures = -9999;
static int32_t qtee8_fpapp_res = -9999, qtee8_gf_lk2_res = -9999;
static uint32_t qtee8_cb_rgn_h, qtee8_cb_rgn_sz;
static uint64_t qtee8_cb_rgn_pa;
static uint64_t qtee8_last_r3;
static int qtee8_km_e = -9999;
static int32_t qtee8_km_res = -9999;
static int32_t qtee8_km_ret_res = -9999;
static int32_t qtee8_gf_alt_ld = -9999;
static uint32_t qtee8_gf_alt_se = 0xffffffffu;
static int32_t qtee8_gf_lk_post = -9999, qtee8_gf_lk_after = -9999;
static uint32_t qtee8_gf_lk_arch;
static uint32_t qtee8_po_se1 = 0xffffffffu, qtee8_po_se0 = 0xffffffffu, qtee8_po_mod = 0xffffffffu;
static int32_t qtee8_fa_ld = -9999;
static uint32_t qtee8_fa_se = 0xffffffffu;
static uint32_t qtee8_fa_r0, qtee8_fa_r1;
static uint32_t qtee8_fg_se = 0xffffffffu, qtee8_fg_found;
static uint64_t qtee8_fg_id;
static int32_t qtee8_fal_load = -9999, qtee8_fal_get = -9999;
static int32_t qtee8_al_os = -9999;
static uint32_t qtee8_k1_err = 0xffffffffu, qtee8_k1_cb;
static int32_t qtee8_l1_open = -9999, qtee8_l1_get = -9999, qtee8_l1_buf = -9999;
static uint64_t qtee8_gf_r3;
static int32_t qtee8_al_open = -9999, qtee8_al_load = -9999, qtee8_al_get = -9999;
static uint32_t qtee8_km_arch, qtee8_km_cb, qtee8_km_send_err = 0xffffffffu;
static int qtee8_lk_e = -9999;
static int32_t qtee8_lk_res = -9999;
static uint32_t qtee8_ucb_h, qtee8_ucb_op, qtee8_ucb_cnt;
static uint32_t qtee8_gf_ver_cb;
static uint32_t qtee8_last_cb_h, qtee8_last_cb_op, qtee8_last_cb_counts;
static int32_t qtee8_last_cb_res;
static uint32_t qtee8_scb_h, qtee8_scb_op, qtee8_scb_counts;
static int32_t qtee8_scb_res;
static uint32_t qtee8_gf_ver_err = 0xffffffffu;
static uint32_t qtee8_gf_spi_err = 0xffffffffu;
static uint32_t qtee8_gf_spi_val;
static int32_t qtee8_gf_bi2_r = -9999, qtee8_gf_sdi_r = -9999, qtee8_gf_det_r = -9999;
static int32_t qtee8_gf_usi_r = -9999, qtee8_gf_detp_r = -9999;
static uint32_t qtee8_gf_bi2_e = 0xffffffffu, qtee8_gf_sdi_e = 0xffffffffu, qtee8_gf_det_e = 0xffffffffu;
static uint32_t qtee8_gf_usi_e = 0xffffffffu, qtee8_gf_detp_e = 0xffffffffu;
static uint32_t qtee8_gf_det_w28, qtee8_gf_usi_w28, qtee8_gf_detp_w28, qtee8_gf_usi_w90;
static uint32_t qtee8_gf_sdi_cb, qtee8_gf_det_cb, qtee8_gf_usi_cb, qtee8_gf_detp_cb, qtee8_gf_spi_cb;
static uint32_t qtee8_gf_sdi_ee, qtee8_gf_usi_ee, qtee8_gf_spi_ee;
static uint32_t qtee8_gf_sdi_r3, qtee8_gf_usi_r3, qtee8_gf_spi_r3;
static uint32_t qtee8_gf_sdi_fsd, qtee8_gf_usi_fsd, qtee8_gf_spi_fsd;
static uint32_t qtee8_gf_sdi_gpd, qtee8_gf_usi_gpd, qtee8_gf_spi_gpd;
static char qtee8_gfus_stages[320] = "pending";
static char qtee8_gfus_stage_cb[320] = "pending";
static struct qtee8_dyn_region qtee8_gf_cmd_rgn;

SYSCTL_DECL(_kern_hakios);
SYSCTL_INT(_kern_hakios, OID_AUTO, qtee_ready, CTLFLAG_RD | CTLFLAG_LOCKED,
    &qtee8_ready, 0, "SM8850 read-only QTEE client ready state");
SYSCTL_INT(_kern_hakios, OID_AUTO, qtee_shm_mode, CTLFLAG_RD | CTLFLAG_LOCKED,
    &qtee8_shm_mode, 0, "SM8850 ShmBridge mode (0=none, 1=hyp, 2=hlos)");
SYSCTL_UINT(_kern_hakios, OID_AUTO, qtee_last_ta_obj, CTLFLAG_RD | CTLFLAG_LOCKED,
    &qtee8_last_ta_obj, 0, "Last loaded gfus_v1 compat TA object handle");
SYSCTL_UINT(_kern_hakios, OID_AUTO, gfus_start_err, CTLFLAG_RD | CTLFLAG_LOCKED,
    &qtee8_gf_start_err, 0, "Stage 3 gfus_v1 startTap (1000/10) gf_error");
SYSCTL_UINT(_kern_hakios, OID_AUTO, gfus_ver_err, CTLFLAG_RD | CTLFLAG_LOCKED,
    &qtee8_gf_ver_err, 0, "Stage 3 gfus_v1 getVersion (1010/105) gf_error");
SYSCTL_UINT(_kern_hakios, OID_AUTO, gfus_spi_err, CTLFLAG_RD | CTLFLAG_LOCKED,
    &qtee8_gf_spi_err, 0, "Stage 3 gfus_v1 spiTest (1003/3) gf_error");
SYSCTL_UINT(_kern_hakios, OID_AUTO, gfus_spi_val, CTLFLAG_RD | CTLFLAG_LOCKED,
    &qtee8_gf_spi_val, 0, "Stage 3 gfus_v1 spiTest result word (+0x20)");
SYSCTL_QUAD(_kern_hakios, OID_AUTO, qtee_time_ops, CTLFLAG_RD | CTLFLAG_LOCKED,
    &qtee8_stats.time_ops, "QTEE TIME listener calls served");
SYSCTL_QUAD(_kern_hakios, OID_AUTO, qtee_rpmb_blocked, CTLFLAG_RD | CTLFLAG_LOCKED,
    &qtee8_stats.rpmb_blocked, "QTEE RPMB listener calls hard-blocked (Stage 2b)");
SYSCTL_QUAD(_kern_hakios, OID_AUTO, qtee_fs_blocked, CTLFLAG_RD | CTLFLAG_LOCKED,
    &qtee8_stats.fs_blocked, "QTEE FS listener calls hard-blocked (Stage 2b)");
SYSCTL_QUAD(_kern_hakios, OID_AUTO, qtee_gpfs_blocked, CTLFLAG_RD | CTLFLAG_LOCKED,
    &qtee8_stats.gpfs_blocked, "QTEE GPFS listener calls hard-blocked (Stage 2b)");
SYSCTL_STRING(_kern_hakios, OID_AUTO, gfus_summary, CTLFLAG_RD | CTLFLAG_LOCKED,
    qtee8_gfus_summary, sizeof(qtee8_gfus_summary), "Latest gfus_v1 probe summary");
SYSCTL_STRING(_kern_hakios, OID_AUTO, gfus_stages, CTLFLAG_RD | CTLFLAG_LOCKED,
    qtee8_gfus_stages, sizeof(qtee8_gfus_stages), "Latest gfus_v1 multi-stage command telemetry");
SYSCTL_STRING(_kern_hakios, OID_AUTO, gfus_stage_cb, CTLFLAG_RD | CTLFLAG_LOCKED,
    qtee8_gfus_stage_cb, sizeof(qtee8_gfus_stage_cb), "Per-stage gfus_v1 callback and blocked-listener telemetry");

static int
sysctl_gfus_log SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
	uint32_t len;

	while (__sync_lock_test_and_set(&qtee8_fp_log_lock, 1u) != 0u) {
		__asm__ volatile ("yield" ::: "memory");
	}
	len = qtee8_fp_log_len;
	__sync_lock_release(&qtee8_fp_log_lock);
	return SYSCTL_OUT(req, qtee8_fp_log, (size_t)len + 1u);
}

SYSCTL_PROC(_kern_hakios, OID_AUTO, gfus_log, CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED,
    NULL, 0, sysctl_gfus_log, "A", "Persistent Goodix gfus_v1/QTEE diagnostic log");

/* ---- Low-level SMC64 + TrustZone waitq support ---- */

static void
qtee8_waitq_woken(uint32_t queue)
{
	for (size_t i = 0; i < sizeof(qtee8_scm_woken) / sizeof(qtee8_scm_woken[0]); i++) {
		if (__sync_bool_compare_and_swap(&qtee8_scm_woken[i], 0ULL, (uint64_t)queue + 1ULL)) {
			return;
		}
	}
}

static bool
qtee8_waitq_ask(void)
{
#if defined(__arm64__) || defined(__aarch64__)
	uint64_t more = 0;
	do {
		register uint64_t x0 __asm__("x0") = QTEE8_SMC_WAITQ_GET_FAST;
		register uint64_t x1 __asm__("x1") = 0;
		register uint64_t x2 __asm__("x2") = 0;
		register uint64_t x3 __asm__("x3") = 0;
		__asm__ volatile("smc #0" : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3) :
		    : "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11",
		      "x12", "x13", "x14", "x15", "x16", "x17", "memory");
		if (x0 != 0) {
			return false;
		}
		more = x3;
		if (x2 == 0) {
			break;
		}
		qtee8_waitq_woken((uint32_t)x1);
	} while (more != 0);
	return true;
#else
	return false;
#endif
}

static bool
qtee8_waitq_wait(uint32_t queue)
{
	for (unsigned ms = 0; ms < 5000u && qtee8_waitq_ask(); ms++) {
		for (size_t i = 0; i < sizeof(qtee8_scm_woken) / sizeof(qtee8_scm_woken[0]); i++) {
			if (__sync_bool_compare_and_swap(&qtee8_scm_woken[i], (uint64_t)queue + 1ULL, 0ULL)) {
				return true;
			}
		}
		delay_for_interval(1, NSEC_PER_MSEC);
	}
	hakios_say("qtee8: waitq %#x timed out\n", queue);
	return false;
}

static int64_t
qtee8_smc64(uint64_t smc_id, uint64_t arginfo, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
    uint64_t *r1_out, uint64_t *r2_out, uint64_t *r3_out)
{
#if defined(__arm64__) || defined(__aarch64__)
	uint64_t x0 = smc_id, x1 = arginfo, x2 = a0, x3 = a1, x4 = a2, x5 = a3, x6 = 0;
	unsigned busy_tries = 0;

	for (unsigned tries = 0; tries < 2000u; tries++) {
		register uint64_t rx0 __asm__("x0") = x0;
		register uint64_t rx1 __asm__("x1") = x1;
		register uint64_t rx2 __asm__("x2") = x2;
		register uint64_t rx3 __asm__("x3") = x3;
		register uint64_t rx4 __asm__("x4") = x4;
		register uint64_t rx5 __asm__("x5") = x5;
		register uint64_t rx6 __asm__("x6") = x6;
		register uint64_t rx7 __asm__("x7") = 0;

		__asm__ volatile("smc #0"
		    : "+r"(rx0), "+r"(rx1), "+r"(rx2), "+r"(rx3),
		      "+r"(rx4), "+r"(rx5), "+r"(rx6), "+r"(rx7)
		    :
		    : "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17", "memory");

		if (rx0 == 1ULL) {
			x0 = 1ULL;
			x6 = rx6;
			delay_for_interval(1, NSEC_PER_MSEC);
			continue;
		}
		int64_t sr0 = (rx0 >> 32) == 0 ? (int64_t)(int32_t)rx0 : (int64_t)rx0;
		if (sr0 == QTEE8_SCM_WAITQ_WAKE) {
			qtee8_waitq_woken((uint32_t)rx1);
			x0 = QTEE8_SMC_WAITQ_ACK;
			x1 = 1u;
			x2 = rx2;
			x3 = x4 = x5 = x6 = 0;
			continue;
		}
		if (sr0 == QTEE8_SCM_WAITQ_SLEEP && qtee8_waitq_wait((uint32_t)rx1)) {
			x0 = QTEE8_SMC_WAITQ_RESUME;
			x1 = 1u;
			x2 = rx2;
			x3 = x4 = x5 = x6 = 0;
			continue;
		}
		if ((sr0 == -12 || sr0 == -3145800) && busy_tries < 200u) {
			busy_tries++;
			x0 = smc_id;
			x1 = arginfo;
			x2 = a0;
			x3 = a1;
			x4 = a2;
			x5 = a3;
			x6 = 0;
			IOSleep(20);
			continue;
		}
		if (r1_out != NULL) {
			*r1_out = rx1;
		}
		if (r2_out != NULL) {
			*r2_out = rx2;
		}
		if (r3_out != NULL) {
			*r3_out = rx3;
		}
		return sr0;
	}
	return -ETIMEDOUT;
#else
	(void)smc_id; (void)arginfo; (void)a0; (void)a1; (void)a2; (void)a3;
	(void)r1_out; (void)r2_out; (void)r3_out;
	return -ENOTSUP;
#endif
}

/* ---- ShmBridge management ---- */

static void
qtee8_shm_enable(void)
{
	uint64_t r1 = 0;
	int64_t sr = qtee8_smc64(QTEE8_SMC_SHM_ENABLE, 0, 0, 0, 0, 0, &r1, NULL, NULL);
	int64_t st = (sr != 0) ? sr : (int64_t)(int32_t)r1;

	if (st == 0 || st == 15) {
		qtee8_shm_enabled = true;
	} else if (st == QTEE8_SHM_NOT_SUPPORTED) {
		qtee8_shm_enabled = false;
	} else {
		qtee8_shm_enabled = true;
	}
	hakios_say("qtee8: shmbridge enable sr=%lld r1=%lld -> enabled=%u\n",
	    (long long)sr, (long long)r1, qtee8_shm_enabled ? 1u : 0u);
}

static int
qtee8_shm_create_try(uint64_t pa, size_t size, int mode, uint64_t *handle_out)
{
	uint64_t a0 = 0, a1 = 0, a2 = 0, a3 = 0, r1 = 0, r2 = 0;
	qtee8_shm_pack_create(pa, size, mode, &a0, &a1, &a2, &a3);

	int64_t sr = qtee8_smc64(QTEE8_SMC_SHM_CREATE, 4ULL, a0, a1, a2, a3, &r1, &r2, NULL);
	if (sr == 0 && (int32_t)r1 == 0) {
		*handle_out = r2;
		return 0;
	}
	hakios_say("qtee8: shmbridge create mode=%d pa=%#llx sz=%zu failed (sr=%lld r1=%lld)\n",
	    mode, (unsigned long long)pa, size, (long long)sr, (long long)(int32_t)r1);
	return EIO;
}

static int
qtee8_shm_alloc(struct qtee8_shm *shm, size_t size)
{
	vm_offset_t va = 0;
	size_t alloc_sz = round_page(size);

	bzero(shm, sizeof(*shm));
	if (kmem_alloc_contig(kernel_map, &va, alloc_sz, PAGE_MASK, 0, 0,
	    KMA_KOBJECT | KMA_ZERO | KMA_DATA, VM_KERN_MEMORY_IOKIT) != KERN_SUCCESS) {
		return ENOMEM;
	}
	uint64_t pa = kvtophys(va);
	if (pa == 0) {
		kmem_free(kernel_map, va, alloc_sz);
		return EFAULT;
	}
	FlushPoC_DcacheRegion(va, alloc_sz);

	shm->va = (uint8_t *)va;
	shm->pa = pa;
	shm->size = alloc_sz;

	if (qtee8_shm_enabled) {
		int e = EIO;
		if (qtee8_shm_mode != 0) {
			e = qtee8_shm_create_try(pa, alloc_sz, qtee8_shm_mode, &shm->bridge_handle);
		} else if (qtee8_shm_create_try(pa, alloc_sz, 1, &shm->bridge_handle) == 0) {
			qtee8_shm_mode = 1;
			e = 0;
		} else if (qtee8_shm_create_try(pa, alloc_sz, 2, &shm->bridge_handle) == 0) {
			qtee8_shm_mode = 2;
			e = 0;
		}
		if (e == 0) {
			shm->registered = true;
		} else {
			/* Retry once after a short sleep in case TrustZone returned waitq sleep (sr=2). */
			IOSleep(100);
			int retry_mode = qtee8_shm_mode != 0 ? qtee8_shm_mode : 1;
			if (qtee8_shm_create_try(pa, alloc_sz, retry_mode, &shm->bridge_handle) == 0) {
				shm->registered = true;
			} else {
				hakios_say("qtee8: shmbridge create retry failed; leaving shm_enabled intact for later calls\n");
			}
		}
	}
	return 0;
}

/* ---- Inbound callback dispatcher (strictly read-only Stage 2b listeners) ---- */

static struct qtee8_dyn_region *
qtee8_dyn_region_by_objid(uint16_t objid)
{
	if (objid < QTEE8_DYN_RGN_OBJID_BASE) {
		return NULL;
	}
	uint32_t slot = (uint32_t)(objid - QTEE8_DYN_RGN_OBJID_BASE);
	if (slot >= QTEE8_COMPAT_MAX_SLOTS || !qtee8_dyn_regions[slot].used) {
		return NULL;
	}
	return &qtee8_dyn_regions[slot];
}

static void
qtee8_listener_dispatch(struct qtee8_listener *l)
{
	switch (l->lid) {
	case QTEE8_LID_TIME: {
		clock_sec_t sec = 0;
		clock_nsec_t nsec = 0;
		clock_get_calendar_nanotime(&sec, &nsec);
		qtee8_dispatch_time_ro(l->shm.va, l->shm.size, (uint64_t)sec, (uint32_t)nsec, &qtee8_stats);
		return;
	}
	case QTEE8_LID_RPMB:
		qtee8_dispatch_rpmb_ro_block(l->shm.va, l->shm.size, &qtee8_stats);
		return;
	case QTEE8_LID_FS:
		qtee8_dispatch_fs_ro_block(l->shm.va, l->shm.size, false, &qtee8_stats);
		return;
	case QTEE8_LID_GPFS:
		qtee8_dispatch_fs_ro_block(l->shm.va, l->shm.size, true, &qtee8_stats);
		return;
	default:
		return;
	}
}

static bool qtee8_trace_cbs;
static uint32_t qtee8_trace_cb_n;

static void
qtee8_handle_inbound_cb(void)
{
	struct qtee8_cb_req *cb = (struct qtee8_cb_req *)qtee8_out_shm.va;
	if (qtee8_out_shm.size < sizeof(*cb) + QTEE8_MAX_ARGS * sizeof(union qtee8_tz_arg)) {
		return;
	}
	uint32_t h = cb->hdr.tzhandle;
	uint32_t op = cb->hdr.op & 0xffffu;
	uint32_t counts = cb->hdr.counts;
	qtee8_last_cb_h = h;
	qtee8_last_cb_op = op;
	qtee8_last_cb_counts = counts;
	qtee8_last_cb_res = -9999;

	if (!QTEE8_HANDLE_IS_LOCAL(h)) {
		cb->result = QTEE8_OBJ_ERR_BADOBJ;
		return;
	}
	uint16_t srvr = QTEE8_HANDLE_SRVR(h);
	uint16_t objid = QTEE8_HANDLE_OBJID(h);

	if (srvr == QTEE8_KRNL_SRVR_ID) {
		switch (op) {
		case 0u: { /* MAP_REGION */
			if (counts != QTEE8_COUNTS_PACK(0, 1, 1, 1) ||
			    cb->args[0].b.offset > qtee8_out_shm.size ||
			    sizeof(struct qtee8_map_info) > qtee8_out_shm.size - cb->args[0].b.offset) {
				cb->result = QTEE8_OBJ_ERR_INVALID;
				return;
			}
			uint32_t rgn_h = (uint32_t)cb->args[1].handle;
			uint16_t rgn_idx = QTEE8_HANDLE_OBJID(rgn_h);
			if (!QTEE8_HANDLE_IS_LOCAL(rgn_h) || QTEE8_HANDLE_SRVR(rgn_h) != QTEE8_MEM_RGN_SRVR_ID ||
			    rgn_idx < 1u) {
				cb->result = QTEE8_OBJ_ERR_BADOBJ;
				return;
			}
			uint64_t rgn_pa = 0, rgn_len = 0;
			uint32_t map_h = 0;
			if (rgn_idx <= QTEE8_NUM_LISTENERS) {
				struct qtee8_listener *l = &qtee8_listeners[rgn_idx - 1u];
				rgn_pa = l->shm.pa;
				rgn_len = l->shm.size;
				map_h = l->mem_map_handle;
			} else {
				struct qtee8_dyn_region *dr = qtee8_dyn_region_by_objid(rgn_idx);
				if (dr == NULL) {
					cb->result = QTEE8_OBJ_ERR_BADOBJ;
					return;
				}
				rgn_pa = dr->shm.pa;
				rgn_len = dr->shm.size;
				map_h = dr->mem_map_handle;
			}
			struct qtee8_map_info info = { .paddr = rgn_pa, .len = rgn_len, .perms = QTEE8_PERM_RW };
			qtee8_cb_rgn_h = rgn_h;
			qtee8_cb_rgn_pa = rgn_pa;
			qtee8_cb_rgn_sz = (uint32_t)rgn_len;
			memcpy(qtee8_out_shm.va + cb->args[0].b.offset, &info, sizeof(info));
			cb->args[2].handle = (int32_t)map_h;
			cb->result = QTEE8_OBJ_OK;
			return;
		}
		case 1u: /* YIELD */
			cb->result = QTEE8_OBJ_OK;
			return;
		case 2u: { /* SLEEP */
			if (counts == QTEE8_COUNTS_PACK(1, 0, 0, 0) &&
			    cb->args[0].b.size >= sizeof(uint32_t) &&
			    cb->args[0].b.offset <= qtee8_out_shm.size &&
			    sizeof(uint32_t) <= qtee8_out_shm.size - cb->args[0].b.offset) {
				uint32_t ms = qtee8_rd_u32(qtee8_out_shm.va + cb->args[0].b.offset);
				IOSleep(MIN(ms, 5000u));
				cb->result = QTEE8_OBJ_OK;
			} else {
				cb->result = QTEE8_OBJ_ERR_INVALID;
			}
			return;
		}
		default:
			cb->result = QTEE8_OBJ_ERR_INVALID;
			return;
		}
	}

	if (srvr == QTEE8_MEM_MAP_SRVR_ID || srvr == QTEE8_MEM_RGN_SRVR_ID) {
		cb->result = (op == QTEE8_OP_RELEASE || op == QTEE8_OP_RETAIN) ? QTEE8_OBJ_OK : QTEE8_OBJ_ERR_INVALID;
		return;
	}

	if (srvr == QTEE8_CBOBJ_SRVR_ID && objid >= 1u && objid <= QTEE8_NUM_LISTENERS) {
		struct qtee8_listener *l = &qtee8_listeners[objid - 1u];
		if (op == 0u) {
			FlushPoC_DcacheRegion((vm_offset_t)l->shm.va, l->shm.size);
			qtee8_listener_dispatch(l);
			FlushPoC_DcacheRegion((vm_offset_t)l->shm.va, l->shm.size);
			if (counts == 0x4020u) {
				cb->args[0].b.size &= ~3u;
				if (cb->args[1].b.size >= 4u &&
				    cb->args[1].b.offset <= qtee8_out_shm.size &&
				    4u <= qtee8_out_shm.size - cb->args[1].b.offset) {
					qtee8_wr_u32(qtee8_out_shm.va + cb->args[1].b.offset, 0);
				}
				for (int i = 2; i < 6; i++) {
					cb->args[i].handle = 0;
				}
			}
			cb->result = QTEE8_OBJ_OK;
			return;
		}
		if (op == 1u || op == QTEE8_OP_RETAIN || op == QTEE8_OP_RELEASE) {
			cb->result = QTEE8_OBJ_OK;
			return;
		}
		cb->result = QTEE8_OBJ_ERR_INVALID;
		return;
	}
	qtee8_ucb_h = h;
	qtee8_ucb_op = op;
	qtee8_ucb_cnt = counts;
	cb->result = QTEE8_OBJ_ERR_BADOBJ;
}

/* ---- SMCInvoke object invocation ---- */

struct qtee8_buf_arg {
	void  *ptr;
	size_t size;
	size_t out_len;
	size_t raw_len;
};

static int
qtee8_invoke(uint32_t obj, uint32_t op,
    struct qtee8_buf_arg *bi, uint32_t n_bi,
    struct qtee8_buf_arg *bo, uint32_t n_bo,
    const uint32_t *oi, uint32_t n_oi,
    uint32_t *oo, uint32_t n_oo,
    int32_t *obj_result_out)
{
	uint32_t n_total = n_bi + n_bo + n_oi + n_oo;
	if (n_total > QTEE8_MAX_ARGS || qtee8_in_shm.va == NULL || qtee8_out_shm.va == NULL) {
		return EINVAL;
	}

	bzero(qtee8_in_shm.va, qtee8_in_shm.size);
	bzero(qtee8_out_shm.va, qtee8_out_shm.size);

	struct qtee8_msg_hdr *hdr = (struct qtee8_msg_hdr *)qtee8_in_shm.va;
	union qtee8_tz_arg *args = (union qtee8_tz_arg *)(qtee8_in_shm.va + sizeof(*hdr));
	size_t off = QTEE8_ALIGN8(sizeof(*hdr) + (size_t)n_total * sizeof(*args));
	uint32_t idx = 0;

	hdr->tzhandle = obj;
	hdr->op = op;
	hdr->counts = QTEE8_COUNTS_PACK(n_bi, n_bo, n_oi, n_oo);

	for (uint32_t i = 0; i < n_bi; i++, idx++) {
		if (off + bi[i].size > qtee8_in_shm.size) {
			return E2BIG;
		}
		args[idx].b.offset = (uint32_t)off;
		args[idx].b.size = (uint32_t)bi[i].size;
		if (bi[i].size > 0 && bi[i].ptr != NULL) {
			memcpy(qtee8_in_shm.va + off, bi[i].ptr, bi[i].size);
		}
		off += QTEE8_ALIGN8(bi[i].size);
	}
	for (uint32_t i = 0; i < n_bo; i++, idx++) {
		if (off + bo[i].size > qtee8_in_shm.size) {
			return E2BIG;
		}
		bo[i].out_len = 0;
		bo[i].raw_len = 0;
		args[idx].b.offset = (uint32_t)off;
		args[idx].b.size = (uint32_t)bo[i].size;
		off += QTEE8_ALIGN8(bo[i].size);
	}
	for (uint32_t i = 0; i < n_oi; i++, idx++) {
		args[idx].handle = (int32_t)oi[i];
	}
	for (uint32_t i = 0; i < n_oo; i++, idx++) {
		args[idx].handle = 0;
	}

	FlushPoC_DcacheRegion((vm_offset_t)qtee8_in_shm.va, qtee8_in_shm.size);
	FlushPoC_DcacheRegion((vm_offset_t)qtee8_out_shm.va, qtee8_out_shm.size);

	uint64_t resp_type = 0, r2 = 0, r3 = 0;
	int64_t sr = qtee8_smc64(qtee8_invoke_smc_id, QTEE8_INVOKE_PARAM_ID,
	    qtee8_in_shm.pa, qtee8_in_shm.size, qtee8_out_shm.pa, qtee8_out_shm.size,
	    &resp_type, &r2, &r3);
	if (sr == -1 && qtee8_invoke_smc_id == QTEE8_SMC_INVOKE) {
		qtee8_invoke_smc_id = QTEE8_SMC_INVOKE_LEGACY;
		sr = qtee8_smc64(qtee8_invoke_smc_id, QTEE8_INVOKE_PARAM_ID,
		    qtee8_in_shm.pa, qtee8_in_shm.size, qtee8_out_shm.pa, qtee8_out_shm.size,
		    &resp_type, &r2, &r3);
	}
	if (sr != 0) {
		hakios_say("qtee8: smc invoke obj=%u op=%u failed sr=%lld\n", obj, op, (long long)sr);
		return EIO;
	}

	uint32_t cb_iter = 0;
	qtee8_last_cb_iters = 0;
	while (resp_type == QTEE8_RESULT_INBOUND_REQ) {
		if (++cb_iter > QTEE8_MAX_CALLBACKS) {
			qtee8_last_cb_iters = cb_iter;
			hakios_say("qtee8: exceeded max callbacks (%u)\n", QTEE8_MAX_CALLBACKS);
			return ELOOP;
		}
		FlushPoC_DcacheRegion((vm_offset_t)qtee8_out_shm.va, qtee8_out_shm.size);
		qtee8_handle_inbound_cb();
		qtee8_last_cb_res = ((struct qtee8_cb_req *)qtee8_out_shm.va)->result;
		if (qtee8_trace_cbs && qtee8_trace_cb_n < 32u) {
			hakios_say("qtee8: cb[%u] obj=%u op=%u: h=%#x cbop=%u cnt=%#x -> res=%d\n",
			    qtee8_trace_cb_n, obj, op, qtee8_last_cb_h, qtee8_last_cb_op,
			    qtee8_last_cb_counts, qtee8_last_cb_res);
			qtee8_trace_cb_n++;
		}
		FlushPoC_DcacheRegion((vm_offset_t)qtee8_out_shm.va, qtee8_out_shm.size);

		sr = qtee8_smc64(QTEE8_SMC_CB_RSP, QTEE8_CB_RSP_PARAM_ID,
		    qtee8_out_shm.pa, qtee8_out_shm.size, 0, 0,
		    &resp_type, &r2, &r3);
		if (sr != 0) {
			qtee8_last_cb_iters = cb_iter;
			hakios_say("qtee8: smc cb_rsp failed sr=%lld\n", (long long)sr);
			return EIO;
		}
	}
	qtee8_last_cb_iters = cb_iter;

	FlushPoC_DcacheRegion((vm_offset_t)qtee8_in_shm.va, qtee8_in_shm.size);
	int32_t obj_res = (int32_t)r2;
	if (obj_result_out != NULL) {
		*obj_result_out = obj_res;
	}
	if (obj_res != QTEE8_OBJ_OK) {
		qtee8_last_r3 = r3;
		hakios_say("qtee8: invoke obj=%u op=%u counts=%#x -> res=%d r3=%#llx cbs=%u\n",
		    obj, op, hdr->counts, obj_res, (unsigned long long)r3, cb_iter);
		return 0;
	}
	for (uint32_t i = 0; i < n_bo; i++) {
		uint32_t ai = n_bi + i;
		uint32_t roff = args[ai].b.offset;
		uint32_t rlen = args[ai].b.size;
		if (roff > qtee8_in_shm.size || rlen > qtee8_in_shm.size - roff) {
			return EPROTO;
		}
		bo[i].raw_len = (size_t)rlen;
		size_t copy_len = MIN((size_t)rlen, bo[i].size);
		if (copy_len > 0 && bo[i].ptr != NULL) {
			memcpy(bo[i].ptr, qtee8_in_shm.va + roff, copy_len);
		}
		bo[i].out_len = copy_len;
	}
	for (uint32_t i = 0; i < n_oo; i++) {
		oo[i] = (uint32_t)args[n_bi + n_bo + n_oi + i].handle;
	}
	return 0;
}

static int
qtee8_client_env_open(uint32_t uid, uint32_t *obj_out)
{
	uint32_t uid_le = uid;
	struct qtee8_buf_arg bi = { .ptr = &uid_le, .size = sizeof(uid_le) };
	int32_t res = -1;
	int e = qtee8_invoke(qtee8_client_env, QTEE8_CLIENTENV_OP_OPEN,
	    &bi, 1, NULL, 0, NULL, 0, obj_out, 1, &res);
	if (e != 0 || res != QTEE8_OBJ_OK || *obj_out == QTEE8_OBJ_NULL) {
		hakios_say("qtee8: IClientEnv_open(uid=%#x) failed (e=%d res=%d obj=%u)\n",
		    uid, e, res, *obj_out);
		return e != 0 ? e : EIO;
	}
	return 0;
}

/* ---- Firmware reader (RAM disk fw/ first, then /fw/ on root volume) ---- */

static bool
qtee8_fw_read_alloc(const char *name, uint8_t **buf_out, uint64_t *size_out, bool *owned_out)
{
	uint64_t size = 0;
	const uint8_t *img = hakios_image_file("fw", name, &size, NULL);
	if (img != NULL && size > 0 && size <= QTEE8_COMPAT_MAX_MBN_SIZE) {
		*buf_out = __DECONST(uint8_t *, img);
		*size_out = size;
		*owned_out = false;
		return true;
	}
	if (rootvnode == NULLVP) {
		return false;
	}
	char path[96];
	snprintf(path, sizeof(path), "/fw/%s", name);
	vfs_context_t ctx = vfs_context_kernel();
	vnode_t vp = NULLVP;
	if (vnode_lookup(path, 0, &vp, ctx) != 0) {
		return false;
	}
	struct vnode_attr attr;
	VATTR_INIT(&attr);
	VATTR_WANTED(&attr, va_data_size);
	if (vnode_getattr(vp, &attr, ctx) != 0 || attr.va_data_size == 0 ||
	    attr.va_data_size > QTEE8_COMPAT_MAX_MBN_SIZE) {
		vnode_put(vp);
		return false;
	}
	uint8_t *data = kalloc_data((size_t)attr.va_data_size, Z_WAITOK);
	if (data == NULL) {
		vnode_put(vp);
		return false;
	}
	int left = 0;
	int error = vn_rdwr(UIO_READ, vp, (caddr_t)data, (int)attr.va_data_size, 0,
	    UIO_SYSSPACE, 0, vfs_context_ucred(ctx), &left, vfs_context_proc(ctx));
	vnode_put(vp);
	if (error != 0 || left != 0) {
		kfree_data(data, (size_t)attr.va_data_size);
		return false;
	}
	*buf_out = data;
	*size_out = attr.va_data_size;
	*owned_out = true;
	return true;
}

static bool
qtee8_read_seg_cb(void *ctx, uint32_t seg_index, uint64_t *size_out, void *dst, uint64_t cap)
{
	const char *fw_base = (const char *)ctx;
	char seg_name[64];
	uint8_t *buf = NULL;
	uint64_t sz = 0;
	bool owned = false;

	snprintf(seg_name, sizeof(seg_name), "%s.b%02u", fw_base, (unsigned)seg_index);
	if (!qtee8_fw_read_alloc(seg_name, &buf, &sz, &owned)) {
		return false;
	}
	*size_out = sz;
	bool ok = (sz <= cap);
	if (ok && dst != NULL) {
		memcpy(dst, buf, (size_t)sz);
	}
	if (owned) {
		kfree_data(buf, (size_t)sz);
	}
	return ok;
}

static int
qtee8_setup_transport_locked(void)
{
	if (qtee8_ready) {
		return 0;
	}
	if (qtee8_in_shm.va == NULL && qtee8_out_shm.va == NULL) {
		qtee8_shm_enable();
	}
	if (qtee8_in_shm.va == NULL && qtee8_shm_alloc(&qtee8_in_shm, QTEE8_MSG_BUF_SIZE) != 0) {
		return ENOMEM;
	}
	if (qtee8_out_shm.va == NULL && qtee8_shm_alloc(&qtee8_out_shm, QTEE8_MSG_BUF_SIZE) != 0) {
		return ENOMEM;
	}
	if (qtee8_client_env == QTEE8_OBJ_NULL) {
		uint32_t cred = QTEE8_OBJ_NULL;
		int32_t res = -1;
		int e = qtee8_invoke(QTEE8_OBJ_ROOT, QTEE8_ROOT_OP_REG_CRED,
		    NULL, 0, NULL, 0, &cred, 1, &qtee8_client_env, 1, &res);
		if (e == 0 && res == QTEE8_OBJ_ERR_INVALID) {
			e = qtee8_invoke(QTEE8_OBJ_ROOT, QTEE8_ROOT_OP_REG_LEGACY,
			    NULL, 0, NULL, 0, &cred, 1, &qtee8_client_env, 1, &res);
		}
		if (e != 0 || res != QTEE8_OBJ_OK || qtee8_client_env == QTEE8_OBJ_NULL) {
			hakios_say("qtee8: root clientEnv open failed (e=%d res=%d)\n", e, res);
			return e != 0 ? e : EIO;
		}
		hakios_say("qtee8: clientEnv opened (handle=%u shm_mode=%d)\n",
		    qtee8_client_env, qtee8_shm_mode);
	}

	/* Register strictly read-only Stage 2b listeners (TIME live; RPMB/FS/GPFS hard-blocked). */
	for (uint32_t i = 0; i < QTEE8_NUM_LISTENERS; i++) {
		struct qtee8_listener *l = &qtee8_listeners[i];
		if (l->active) {
			continue;
		}
		if (l->shm.va == NULL && qtee8_shm_alloc(&l->shm, QTEE8_LISTENER_BUF_SIZE) != 0) {
			return ENOMEM;
		}
		l->cbo_handle = QTEE8_HANDLE_MAKE_LOCAL(QTEE8_CBOBJ_SRVR_ID, i + 1u);
		l->mem_rgn_handle = QTEE8_HANDLE_MAKE_LOCAL(QTEE8_MEM_RGN_SRVR_ID, i + 1u);
		l->mem_map_handle = QTEE8_HANDLE_MAKE_LOCAL(QTEE8_MEM_MAP_SRVR_ID, i + 1u);

		if (qtee8_client_env_open(QTEE8_UID_REG_LISTENER, &l->reg_obj) != 0) {
			continue;
		}
		uint32_t lid = l->lid;
		struct qtee8_buf_arg bi = { .ptr = &lid, .size = sizeof(lid) };
		uint32_t oi[2] = { l->cbo_handle, l->mem_rgn_handle };
		int32_t res = -1;
		int e = qtee8_invoke(l->reg_obj, 0u, &bi, 1, NULL, 0, oi, 2, NULL, 0, &res);
		if (e == 0 && res == QTEE8_OBJ_ERR_BUSY) {
			uint64_t dr1 = 0;
			(void)qtee8_smc64(QTEE8_SMC_QSEOS_DEREG_LID, 1ULL, lid, 0, 0, 0, &dr1, NULL, NULL);
			res = -1;
			e = qtee8_invoke(l->reg_obj, 0u, &bi, 1, NULL, 0, oi, 2, NULL, 0, &res);
		}
		if (e == 0 && res == QTEE8_OBJ_OK) {
			l->active = true;
			qtee8_gf_lmask |= (1u << i);
			hakios_say("qtee8: listener %s (lid=%#x) registered (read-only)\n", l->name, l->lid);
		} else {
			hakios_say("qtee8: listener %s (lid=%#x) failed (e=%d res=%d)\n", l->name, l->lid, e, res);
		}
	}

	if (qtee8_compat_loader == QTEE8_OBJ_NULL &&
	    qtee8_client_env_open(QTEE8_UID_COMPAT_APPLOADER, &qtee8_compat_loader) == 0) {
		hakios_say("qtee8: CQSEEComCompatAppLoader (uid=0x7a) opened (handle=%u)\n",
		    qtee8_compat_loader);
	}
	/* NOTE: Do NOT call QTEE8_SMC_REGISTER_LOG_BUF (0x72000106) on popsicle: caused reboot in r24. */
	qtee8_ready = 1;
	return 0;
}

/* A/B check: test builtin keymaster64 OP_LOOKUP + read-only 0x220e over OP_SEND. */
static void
qtee8_probe_km_locked(void)
{
	if (qtee8_compat_loader == QTEE8_OBJ_NULL) {
		return;
	}
	const char *km_name = "keymaster64";
	uint32_t arch_type = 0;
	uint32_t km_obj = QTEE8_OBJ_NULL;
	struct qtee8_buf_arg bi = { .ptr = __DECONST(char *, km_name), .size = strlen(km_name) };
	struct qtee8_buf_arg bo = { .ptr = &arch_type, .size = sizeof(arch_type) };
	int32_t res = -1;
	int e = qtee8_invoke(qtee8_compat_loader, QTEE8_COMPAT_LOADER_OP_LOOKUP,
	    &bi, 1, &bo, 1, NULL, 0, &km_obj, 1, &res);
	qtee8_km_e = e;
	qtee8_km_res = res;
	qtee8_km_arch = arch_type;
	if (e != 0 || res != QTEE8_OBJ_OK || km_obj == QTEE8_OBJ_NULL) {
		hakios_say("qtee8: km lookup failed e=%d res=%d\n", e, res);
		return;
	}
	uint8_t req[4] = { 0x0e, 0x22, 0x00, 0x00 }; /* 0x220e KM_NEW_GET_HMAC_SHARING_PARAMS (RO) */
	uint8_t req_echo[4] = { 0 };
	uint8_t rsp[256];
	uint8_t rsp_out[256];
	bzero(rsp, sizeof(rsp));
	bzero(rsp_out, sizeof(rsp_out));
	uint32_t is64 = (arch_type == 1u) ? 0u : 1u;
	struct qtee8_buf_arg sbi[4] = {
		{ .ptr = req, .size = sizeof(req) },
		{ .ptr = rsp, .size = sizeof(rsp) },
		{ .ptr = NULL, .size = 0 },
		{ .ptr = &is64, .size = sizeof(is64) },
	};
	struct qtee8_buf_arg sbo[2] = {
		{ .ptr = req_echo, .size = sizeof(req_echo) },
		{ .ptr = rsp_out, .size = sizeof(rsp_out) },
	};
	uint32_t soi[4] = { QTEE8_OBJ_NULL, QTEE8_OBJ_NULL, QTEE8_OBJ_NULL, QTEE8_OBJ_NULL };
	int32_t sres = -1;
	int se = qtee8_invoke(km_obj, QTEE8_COMPAT_APP_OP_SEND, sbi, 4, sbo, 2, soi, 4, NULL, 0, &sres);
	qtee8_km_cb = qtee8_last_cb_iters;
	qtee8_km_send_err = (((uint32_t)se & 0xffffu) << 16) | ((uint32_t)sres & 0xffffu);
	hakios_say("qtee8: km 0x220e se=%d sres=%d st=%d clen=%u cb=%u\n",
	    se, sres, (int32_t)qtee8_rd_u32(rsp_out), qtee8_rd_u32(rsp_out + 4), qtee8_km_cb);
	/* Control check: compare OP_RETAIN on live keymaster64 handle vs gfus_v1 (-92). */
	int32_t km_rres = -1;
	int km_re = qtee8_invoke(km_obj, QTEE8_OP_RETAIN, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &km_rres);
	qtee8_km_ret_res = (km_re == 0) ? km_rres : -km_re;
	if (km_re == 0 && km_rres == QTEE8_OBJ_OK) {
		int32_t krel = 0;
		(void)qtee8_invoke(km_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &krel);
	}
	int32_t cres = 0;
	(void)qtee8_invoke(km_obj, QTEE8_COMPAT_APP_OP_DISCONNECT, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &cres);
	(void)qtee8_invoke(km_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &cres);
}

static int
qtee8_send_gf_cmd_locked(uint32_t app_obj, uint32_t arch_type,
    uint8_t *cmd_buf, uint32_t cmd_len, uint32_t *env_err_out, uint32_t *cmd_err_out)
{
	if (app_obj == QTEE8_OBJ_NULL || cmd_buf == NULL || cmd_len < GF_CMD_MIN_SIZE ||
	    (cmd_len & 3u) != 0 || cmd_len > GF_QSEE_SHARED_BUF_SIZE) {
		return EINVAL;
	}
	uint32_t req_target = qtee8_rd_u32(cmd_buf + 4);
	uint32_t req_cmd_id = qtee8_rd_u32(cmd_buf + 8);
	if (!qtee8_gf_cmd_rgn.used) {
		if (qtee8_shm_alloc(&qtee8_gf_cmd_rgn.shm, GF_QSEE_SHARED_BUF_SIZE) != 0) {
			return ENOMEM;
		}
		qtee8_dyn_regions[1].used = true;
		qtee8_dyn_regions[1].shm = qtee8_gf_cmd_rgn.shm;
		qtee8_dyn_regions[1].mem_rgn_handle =
		    QTEE8_HANDLE_MAKE_LOCAL(QTEE8_MEM_RGN_SRVR_ID, QTEE8_DYN_RGN_OBJID_BASE + 1u);
		qtee8_dyn_regions[1].mem_map_handle =
		    QTEE8_HANDLE_MAKE_LOCAL(QTEE8_MEM_MAP_SRVR_ID, QTEE8_DYN_RGN_OBJID_BASE + 1u);
		qtee8_gf_cmd_rgn = qtee8_dyn_regions[1];
	}

	bzero(qtee8_gf_cmd_rgn.shm.va, qtee8_gf_cmd_rgn.shm.size);
	memcpy(qtee8_gf_cmd_rgn.shm.va, cmd_buf, cmd_len);
	FlushPoC_DcacheRegion((vm_offset_t)qtee8_gf_cmd_rgn.shm.va, qtee8_gf_cmd_rgn.shm.size);

	uint8_t req[GF_QSEE_ENVELOPE_SIZE];
	uint8_t req_echo[GF_QSEE_ENVELOPE_SIZE];
	uint8_t resp[GF_QSEE_ENVELOPE_SIZE];
	uint8_t resp_out[GF_QSEE_ENVELOPE_SIZE];
	clock_sec_t sec = 0;
	clock_nsec_t nsec = 0;
	clock_get_calendar_nanotime(&sec, &nsec);
	uint32_t seq = ++qtee8_gf_seq;
	qtee8_gf_envelope_encode(req, cmd_len, seq, (uint64_t)sec * 1000ULL,
	    0u, 0u, 0u); /* dsp_buf_len=0 skips DSP carveout reg in gfus_v1 0xfa68/0xfc64 */
	bzero(req_echo, sizeof(req_echo));
	bzero(resp, sizeof(resp));
	bzero(resp_out, sizeof(resp_out));

	/* Verified from libQSEEComAPI.so QSEECom_send_modified_cmd (OP_SEND, counts=0x0424),
	 * libgf_hal.so 0x31204 (ifd.data[0].cmd_buf_offset = 0x00), and gfus_v1.b01 0xfb08 (ldr x20, [x19]). */
	uint32_t offsets[4] = { GF_QSEE_CMD_BUF_OFFSET, 0u, 0u, 0u };
	uint32_t is64 = (arch_type == 2u) ? 1u : 0u;
	struct qtee8_buf_arg bi[4] = {
		{ .ptr = req, .size = sizeof(req) },
		{ .ptr = resp, .size = sizeof(resp) },
		{ .ptr = offsets, .size = sizeof(offsets) },
		{ .ptr = &is64, .size = sizeof(is64) },
	};
	struct qtee8_buf_arg bo[2] = {
		{ .ptr = req_echo, .size = sizeof(req_echo) },
		{ .ptr = resp_out, .size = sizeof(resp_out) },
	};
	uint32_t oi[4] = { qtee8_gf_cmd_rgn.mem_rgn_handle, QTEE8_OBJ_NULL, QTEE8_OBJ_NULL, QTEE8_OBJ_NULL };
	int32_t res = -1;
	int e = qtee8_invoke(app_obj, QTEE8_COMPAT_APP_OP_SEND, bi, 4, bo, 2, oi, 4, NULL, 0, &res);

	FlushPoC_DcacheRegion((vm_offset_t)qtee8_gf_cmd_rgn.shm.va, qtee8_gf_cmd_rgn.shm.size);
	memcpy(cmd_buf, qtee8_gf_cmd_rgn.shm.va, cmd_len);

	if (env_err_out != NULL) {
		*env_err_out = qtee8_gf_envelope_error(resp_out);
	}
	if (cmd_err_out != NULL) {
		*cmd_err_out = qtee8_gf_cmd_error(cmd_buf, cmd_len);
		if (*cmd_err_out != 0u) {
			hakios_say("qtee8: gfus resp_env(t=%u id=%u): +0c=%#x +10=%#x +14=%#x +18=%#x +1c=%#x\n",
			    req_target, req_cmd_id,
			    qtee8_rd_u32(resp_out + 0x0cu), qtee8_rd_u32(resp_out + 0x10u),
			    qtee8_rd_u32(resp_out + 0x14u), qtee8_rd_u32(resp_out + 0x18u),
			    qtee8_rd_u32(resp_out + 0x1cu));
		}
	}
	if (e == 0 && res == QTEE8_OBJ_OK) {
		uint64_t echo00 = qtee8_rd_u64(req_echo + 0x00u);
		if (echo00 != qtee8_gf_cmd_rgn.shm.pa) {
			hakios_say("qtee8: WARN gfus echo00=%#llx != rgn_pa=%#llx (is64=%u)\n",
			    (unsigned long long)echo00, (unsigned long long)qtee8_gf_cmd_rgn.shm.pa, is64);
		}
	}
	if (e != 0 || res != QTEE8_OBJ_OK) {
		hakios_say("qtee8: gfus send(t=%u id=%u len=%u) invoke failed e=%d res=%d\n",
		    req_target, req_cmd_id, cmd_len, e, res);
		if (cmd_err_out != NULL) {
			*cmd_err_out = (((uint32_t)e & 0xffffu) << 16) | ((uint32_t)res & 0xffffu);
		}
		return e != 0 ? e : EIO;
	}
	return 0;
}

static uint32_t
qtee8_fresh_load_gfus_locked(struct qtee8_dyn_region *r, uint32_t prev_obj)
{
	if (prev_obj != QTEE8_OBJ_NULL) {
		int32_t ures = 0;
		(void)qtee8_invoke(prev_obj, QTEE8_COMPAT_APP_OP_UNLOAD, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &ures);
		(void)qtee8_invoke(prev_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &ures);
	}
	const char *ta_name = "fingerprint"; /* gfus_v1.b02 metadata: n=fingerprint */
	uint32_t app_obj = QTEE8_OBJ_NULL;
	struct qtee8_buf_arg bi = { .ptr = __DECONST(char *, ta_name), .size = strlen(ta_name) };
	uint32_t oi = r->mem_rgn_handle;
	int32_t res = -1;
	int e = qtee8_invoke(qtee8_compat_loader, QTEE8_COMPAT_LOADER_OP_REGION,
	    &bi, 1, NULL, 0, &oi, 1, &app_obj, 1, &res);
	if (e == 0 && res == QTEE8_OBJ_OK && app_obj != QTEE8_OBJ_NULL) {
		qtee8_last_ta_obj = app_obj;
		return app_obj;
	}
	return QTEE8_OBJ_NULL;
}

static uint32_t
qtee8_probe_gfus_ro_cmds_locked(struct qtee8_dyn_region *r, uint32_t app_obj, uint32_t arch_type)
{
	uint8_t cmd[GF_GET_VERSION_SIZE];
	uint32_t env_err = 0, cmd_err = 0;

	qtee8_gf_arch = arch_type;
	qtee8_log_fp_hw_state();

	/* r43 Control B: skip no-MEM_RGN Exp A/B so first call to gfus_v1 uses 16KB MEM_RGN cleanly. */
	qtee8_gf_dir_cb = 0;
	qtee8_gf_dir_err = 0xffffu;
	qtee8_gf_dirb_cb = 0;
	qtee8_gf_dirb_err = 0xffffu;
	qtee8_trace_cbs = true;
	qtee8_trace_cb_n = 0;
	if (app_obj == QTEE8_OBJ_NULL) {
		qtee8_trace_cbs = false;
		return QTEE8_OBJ_NULL;
	}
	qtee8_gf_cmd_encode(cmd, GF_GET_VERSION_SIZE, GF_TARGET_DEBUG, GF_CMD_GET_VERSION);
	if (qtee8_send_gf_cmd_locked(app_obj, arch_type, cmd, GF_GET_VERSION_SIZE, &env_err, &cmd_err) == 0) {
		qtee8_gf_ver_res = 0;
		qtee8_gf_ver_err = cmd_err;
		qtee8_gf_ver_cb = qtee8_last_cb_iters;
		qtee8_scb_h = qtee8_last_cb_h;
		qtee8_scb_op = qtee8_last_cb_op;
		qtee8_scb_counts = qtee8_last_cb_counts;
		qtee8_scb_res = qtee8_last_cb_res;
		hakios_say("qtee8: gfus getVersion(1010/105) env_err=%u cmd_err=%u cb=%u w0=%#x w1=%#x w2=%#x w3=%#x w4=%#x\n",
		    env_err, cmd_err, qtee8_last_cb_iters,
		    qtee8_rd_u32(cmd + 0x00), qtee8_rd_u32(cmd + 0x0c),
		    qtee8_rd_u32(cmd + 0x10), qtee8_rd_u32(cmd + 0x14), qtee8_rd_u32(cmd + 0x18));
		{
			unsigned nz = 0;
			for (size_t off = 0; off + 4u <= GF_GET_VERSION_SIZE && nz < 12; off += 4u) {
				uint32_t v = qtee8_rd_u32(cmd + off);
				if (v != 0 && off != 0x04u && off != 0x08u) {
					hakios_say("qtee8: gfus getVersion_nz[+%#zx]=%#x\n", off, v);
					nz++;
				}
			}
			if (nz == 0) {
				hakios_say("qtee8: gfus getVersion_nz: none (all zero past target/cmd_id)\n");
			}
		}
	} else {
		qtee8_gf_ver_res = -1;
		qtee8_gf_ver_err = cmd_err;
		qtee8_gf_ver_cb = qtee8_last_cb_iters;
		qtee8_scb_h = qtee8_last_cb_h;
		qtee8_scb_op = qtee8_last_cb_op;
		qtee8_scb_counts = qtee8_last_cb_counts;
		qtee8_scb_res = qtee8_last_cb_res;
		hakios_say("qtee8: gfus ControlB first-shot getVersion failed err=%#x cb=%u r3=%#llx\n",
		    cmd_err, qtee8_last_cb_iters, (unsigned long long)qtee8_last_r3);
	}
	qtee8_trace_cbs = false;

	/* r60: keep callback trace ON across all FP commands; probe sensorDetect with 0x30 (0x6654),
	 * sensorInit with 0x80 (0x6800), then RE-RUN sensorDetect after sensorInit, and dump non-zero words. */
	if (qtee8_gf_ver_res != 0) {
		app_obj = qtee8_fresh_load_gfus_locked(r, app_obj);
		if (app_obj == QTEE8_OBJ_NULL) {
			return QTEE8_OBJ_NULL;
		}
	}
	qtee8_trace_cbs = true;
	qtee8_trace_cb_n = 0;
	/* r62: r61 proved baseInit(1000/2) SUCCEEDS (0) and returns 64-bit data at +0x20/+0x24,
	 * while 1000/1 and 1000/14 failed (-90) and triggered fresh reload (wiping 1000/2's state!).
	 * Call ONLY 1000/2 here so sensorDetect/sensorInit/spiTest run against the initialized TA. */
	{
		const uint32_t ilen = 0x100u;
		qtee8_gf_cmd_encode(cmd, ilen, GF_TARGET_BASE, 2u);
		int ir = qtee8_send_gf_cmd_locked(app_obj, arch_type, cmd, ilen, &env_err, &cmd_err);
		qtee8_gf_bi2_r = ir;
		qtee8_gf_bi2_e = cmd_err;
		hakios_say("qtee8: gfus baseInit(1000/2 len=%#x) res=%d env_err=%u cmd_err=%u r3=%#x cb=%u\n",
		    ilen, ir, env_err, cmd_err, qtee8_rd_u32(cmd + 0x0c), qtee8_last_cb_iters);
		if (ir == 0) {
			hakios_say("qtee8: gfus bi2_raw: +0c=%#x +10=%#x +14=%#x +18=%#x +1c=%#x +20=%#x +24=%#x +28=%#x +2c=%#x\n",
			    qtee8_rd_u32(cmd + 0x0cu), qtee8_rd_u32(cmd + 0x10u), qtee8_rd_u32(cmd + 0x14u),
			    qtee8_rd_u32(cmd + 0x18u), qtee8_rd_u32(cmd + 0x1cu), qtee8_rd_u32(cmd + 0x20u),
			    qtee8_rd_u32(cmd + 0x24u), qtee8_rd_u32(cmd + 0x28u), qtee8_rd_u32(cmd + 0x2cu));
		} else {
			app_obj = qtee8_fresh_load_gfus_locked(r, app_obj);
			if (app_obj == QTEE8_OBJ_NULL) {
				qtee8_trace_cbs = false;
				return QTEE8_OBJ_NULL;
			}
		}
	}
	/* r64: libgf_hal.so verified order & exact command IDs/sizes:
	 *   SensorDetector::init()         = 1002/0 len=0x28 (+0x20 = local epoch seconds u64)
	 *   SensorDetector::detectSensor() = 1002/1 len=0x30
	 *   UsSensor::init()               = 1002/2 len=0x118
	 * Previously 1002/0 and 1002/1 were swapped and 1002/2 was never called. */
	{
		clock_sec_t sec = 0;
		clock_nsec_t nsec = 0;
		clock_get_calendar_nanotime(&sec, &nsec);
		if ((uint64_t)sec < 1700000000ULL) {
			sec = 1767000000ULL;
		}
		qtee8_gf_cmd_encode(cmd, GF_SENSOR_INIT_SIZE, GF_TARGET_SENSOR, GF_CMD_SENSOR_INIT);
		qtee8_wr_u64(cmd + 0x20u, (uint64_t)sec);
		uint64_t fs0 = qtee8_stats.fs_blocked, gp0 = qtee8_stats.gpfs_blocked;
		int di_r = qtee8_send_gf_cmd_locked(app_obj, arch_type, cmd, GF_SENSOR_INIT_SIZE, &env_err, &cmd_err);
		qtee8_gf_sdi_r = di_r;
		qtee8_gf_sdi_e = cmd_err;
		qtee8_gf_sdi_cb = qtee8_last_cb_iters;
		qtee8_gf_sdi_ee = env_err;
		qtee8_gf_sdi_r3 = qtee8_rd_u32(cmd + 0x0cu);
		qtee8_gf_sdi_fsd = (uint32_t)(qtee8_stats.fs_blocked - fs0);
		qtee8_gf_sdi_gpd = (uint32_t)(qtee8_stats.gpfs_blocked - gp0);
		hakios_say("qtee8: gfus sensorDetInit(1002/0 len=%#x sec=%llu) res=%d env_err=%u cmd_err=%u r3=%#x cb=%u\n",
		    GF_SENSOR_INIT_SIZE, (unsigned long long)sec, di_r, env_err, cmd_err,
		    qtee8_rd_u32(cmd + 0x0cu), qtee8_last_cb_iters);
		if (di_r == 0) {
			hakios_say("qtee8: gfus sdi_raw: +0c=%#x +10=%#x +14=%#x +18=%#x +1c=%#x +20=%#x +24=%#x\n",
			    qtee8_rd_u32(cmd + 0x0cu), qtee8_rd_u32(cmd + 0x10u), qtee8_rd_u32(cmd + 0x14u),
			    qtee8_rd_u32(cmd + 0x18u), qtee8_rd_u32(cmd + 0x1cu), qtee8_rd_u32(cmd + 0x20u),
			    qtee8_rd_u32(cmd + 0x24u));
		}
		if (di_r != 0) {
			app_obj = qtee8_fresh_load_gfus_locked(r, app_obj);
			if (app_obj == QTEE8_OBJ_NULL) {
				qtee8_trace_cbs = false;
				return QTEE8_OBJ_NULL;
			}
		}
	}
	{
		qtee8_gf_cmd_encode(cmd, GF_SENSOR_DETECT_SIZE, GF_TARGET_SENSOR, GF_CMD_SENSOR_DETECT);
		int det_r = qtee8_send_gf_cmd_locked(app_obj, arch_type, cmd, GF_SENSOR_DETECT_SIZE, &env_err, &cmd_err);
		qtee8_gf_det_r = det_r;
		qtee8_gf_det_e = cmd_err;
		qtee8_gf_det_cb = qtee8_last_cb_iters;
		qtee8_gf_det_w28 = det_r == 0 ? qtee8_rd_u32(cmd + 0x28u) : 0u;
		hakios_say("qtee8: gfus sensorDetect(1002/1 len=%#x) res=%d env_err=%u cmd_err=%u r3=%#x cb=%u\n",
		    GF_SENSOR_DETECT_SIZE, det_r, env_err, cmd_err, qtee8_rd_u32(cmd + 0x0cu), qtee8_last_cb_iters);
		if (det_r == 0) {
			hakios_say("qtee8: gfus det_raw: +0c=%#x +10=%#x +14=%#x +18=%#x +1c=%#x +20=%#x +24=%#x +28=%#x +2c=%#x\n",
			    qtee8_rd_u32(cmd + 0x0cu), qtee8_rd_u32(cmd + 0x10u), qtee8_rd_u32(cmd + 0x14u),
			    qtee8_rd_u32(cmd + 0x18u), qtee8_rd_u32(cmd + 0x1cu), qtee8_rd_u32(cmd + 0x20u),
			    qtee8_rd_u32(cmd + 0x24u), qtee8_rd_u32(cmd + 0x28u), qtee8_rd_u32(cmd + 0x2cu));
		} else {
			app_obj = qtee8_fresh_load_gfus_locked(r, app_obj);
			if (app_obj == QTEE8_OBJ_NULL) {
				qtee8_trace_cbs = false;
				return QTEE8_OBJ_NULL;
			}
		}
	}
	{
		qtee8_gf_cmd_encode(cmd, GF_US_SENSOR_INIT_SIZE, GF_TARGET_SENSOR, GF_CMD_US_SENSOR_INIT);
		/* r79: gfus_v1.b01 static disassembly (0x1b6dc -> 0x1ed64 -> 0x1eddc: cbz w19, 0x1ede8; 1ede0: mov w21, #0x3ec)
		 * proved +0x100 is screen_id and popsicle ultrasonic sensor requires screen_id=0 (passing 1 directly returned 0x3ec). */
		memcpy(cmd + 0xc0u, "popsicle", 8u);
		cmd[0x100u] = 0u;
		uint64_t fs0 = qtee8_stats.fs_blocked, gp0 = qtee8_stats.gpfs_blocked;
		int usi_r = qtee8_send_gf_cmd_locked(app_obj, arch_type, cmd, GF_US_SENSOR_INIT_SIZE, &env_err, &cmd_err);
		qtee8_gf_usi_r = usi_r;
		qtee8_gf_usi_e = cmd_err;
		qtee8_gf_usi_cb = qtee8_last_cb_iters;
		qtee8_gf_usi_ee = env_err;
		qtee8_gf_usi_r3 = qtee8_rd_u32(cmd + 0x0cu);
		qtee8_gf_usi_fsd = (uint32_t)(qtee8_stats.fs_blocked - fs0);
		qtee8_gf_usi_gpd = (uint32_t)(qtee8_stats.gpfs_blocked - gp0);
		qtee8_gf_usi_w28 = usi_r == 0 ? qtee8_rd_u32(cmd + 0x28u) : 0u;
		qtee8_gf_usi_w90 = usi_r == 0 ? qtee8_rd_u32(cmd + 0x90u) : 0u;
		hakios_say("qtee8: gfus usSensorInit(1002/2 len=%#x) res=%d env_err=%u cmd_err=%u r3=%#x cb=%u\n",
		    GF_US_SENSOR_INIT_SIZE, usi_r, env_err, cmd_err, qtee8_rd_u32(cmd + 0x0cu), qtee8_last_cb_iters);
		if (usi_r == 0) {
			hakios_say("qtee8: gfus usi_raw: +0c=%#x +10=%#x +14=%#x +18=%#x +1c=%#x +20=%#x +24=%#x +28=%#x +2c=%#x\n",
			    qtee8_rd_u32(cmd + 0x0cu), qtee8_rd_u32(cmd + 0x10u), qtee8_rd_u32(cmd + 0x14u),
			    qtee8_rd_u32(cmd + 0x18u), qtee8_rd_u32(cmd + 0x1cu), qtee8_rd_u32(cmd + 0x20u),
			    qtee8_rd_u32(cmd + 0x24u), qtee8_rd_u32(cmd + 0x28u), qtee8_rd_u32(cmd + 0x2cu));
			unsigned nz = 0;
			for (size_t off = 0x30u; off + 4u <= GF_US_SENSOR_INIT_SIZE && nz < 32; off += 4u) {
				uint32_t v = qtee8_rd_u32(cmd + off);
				if (v != 0) {
					hakios_say("qtee8: gfus usi_nz[+%#zx]=%#x\n", off, v);
					nz++;
				}
			}
			hakios_say("qtee8: gfus usi_tail: +c0=%#x +c4=%#x +c8=%#x +100=%#x +104=%#x +108=%#x +10c=%#x +110=%#x\n",
			    qtee8_rd_u32(cmd + 0xc0u), qtee8_rd_u32(cmd + 0xc4u), qtee8_rd_u32(cmd + 0xc8u),
			    qtee8_rd_u32(cmd + 0x100u), qtee8_rd_u32(cmd + 0x104u), qtee8_rd_u32(cmd + 0x108u),
			    qtee8_rd_u32(cmd + 0x10cu), qtee8_rd_u32(cmd + 0x110u));
		}
		hakios_say("qtee8: fp_hw_post_init:\n");
		qtee8_log_fp_hw_state();
		/* r68: re-run read-only sensorDetect(1002/1) AFTER usSensorInit(1002/2) mutated TA state (+0x28: 0xa->0xf, +0x90=0x10001). */
		{
			qtee8_gf_cmd_encode(cmd, GF_SENSOR_DETECT_SIZE, GF_TARGET_SENSOR, GF_CMD_SENSOR_DETECT);
			int dp_r = qtee8_send_gf_cmd_locked(app_obj, arch_type, cmd, GF_SENSOR_DETECT_SIZE, &env_err, &cmd_err);
			qtee8_gf_detp_r = dp_r;
			qtee8_gf_detp_e = cmd_err;
			qtee8_gf_detp_cb = qtee8_last_cb_iters;
			qtee8_gf_detp_w28 = dp_r == 0 ? qtee8_rd_u32(cmd + 0x28u) : 0u;
			hakios_say("qtee8: gfus sensorDetect_post(1002/1) res=%d env_err=%u cmd_err=%u r3=%#x cb=%u\n",
			    dp_r, env_err, cmd_err, qtee8_rd_u32(cmd + 0x0cu), qtee8_last_cb_iters);
			if (dp_r == 0) {
				hakios_say("qtee8: gfus det_post_raw: +0c=%#x +10=%#x +14=%#x +18=%#x +1c=%#x +20=%#x +24=%#x +28=%#x +2c=%#x\n",
				    qtee8_rd_u32(cmd + 0x0cu), qtee8_rd_u32(cmd + 0x10u), qtee8_rd_u32(cmd + 0x14u),
				    qtee8_rd_u32(cmd + 0x18u), qtee8_rd_u32(cmd + 0x1cu), qtee8_rd_u32(cmd + 0x20u),
				    qtee8_rd_u32(cmd + 0x24u), qtee8_rd_u32(cmd + 0x28u), qtee8_rd_u32(cmd + 0x2cu));
			}
		}
		if (usi_r != 0) {
			app_obj = qtee8_fresh_load_gfus_locked(r, app_obj);
			if (app_obj == QTEE8_OBJ_NULL) {
				qtee8_trace_cbs = false;
				return QTEE8_OBJ_NULL;
			}
		}
	}
	qtee8_gf_cmd_encode(cmd, GF_SPI_TEST_SIZE, GF_TARGET_TEST, GF_CMD_SPI_TEST);
	{
		uint64_t fs0 = qtee8_stats.fs_blocked, gp0 = qtee8_stats.gpfs_blocked;
		int spi_r = qtee8_send_gf_cmd_locked(app_obj, arch_type, cmd, GF_SPI_TEST_SIZE, &env_err, &cmd_err);
		qtee8_gf_spi_cb = qtee8_last_cb_iters;
		qtee8_gf_spi_ee = env_err;
		qtee8_gf_spi_r3 = qtee8_rd_u32(cmd + 0x0cu);
		qtee8_gf_spi_fsd = (uint32_t)(qtee8_stats.fs_blocked - fs0);
		qtee8_gf_spi_gpd = (uint32_t)(qtee8_stats.gpfs_blocked - gp0);
		if (spi_r == 0) {
			qtee8_gf_spi_res = 0;
			qtee8_gf_spi_err = cmd_err;
			qtee8_gf_spi_val = qtee8_gf_spi_test_result(cmd, GF_SPI_TEST_SIZE);
			hakios_say("qtee8: gfus spiTest(1003/3) env_err=%u cmd_err=%u r3=%#x val=%#x cb=%u (exp chip_id=0x20a, dev_id=2 960kHz)\n",
			    env_err, cmd_err, qtee8_rd_u32(cmd + 0x0c), qtee8_gf_spi_val, qtee8_last_cb_iters);
			hakios_say("qtee8: gfus spi_raw: +0c=%#x +10=%#x +14=%#x +18=%#x +1c=%#x +20=%#x +24=%#x\n",
			    qtee8_rd_u32(cmd + 0x0cu), qtee8_rd_u32(cmd + 0x10u), qtee8_rd_u32(cmd + 0x14u),
			    qtee8_rd_u32(cmd + 0x18u), qtee8_rd_u32(cmd + 0x1cu), qtee8_rd_u32(cmd + 0x20u),
			    qtee8_rd_u32(cmd + 0x24u));
			for (size_t off = 0, nz = 0; off + 4u <= GF_SPI_TEST_SIZE && nz < 12; off += 4u) {
				uint32_t v = qtee8_rd_u32(cmd + off);
				if (v != 0 && off != 0x04u && off != 0x08u) {
					hakios_say("qtee8: gfus spi_nz[+%#zx]=%#x\n", off, v);
					nz++;
				}
			}
		} else {
			qtee8_gf_spi_res = -1;
			qtee8_gf_spi_err = cmd_err;
		}
	}

	if (qtee8_gf_spi_res != 0) {
		app_obj = qtee8_fresh_load_gfus_locked(r, app_obj);
		if (app_obj == QTEE8_OBJ_NULL) {
			qtee8_trace_cbs = false;
			return QTEE8_OBJ_NULL;
		}
	}
	qtee8_gf_cmd_encode(cmd, GF_START_TAP_SIZE, GF_TARGET_BASE, GF_CMD_START_TAP);
	if (qtee8_send_gf_cmd_locked(app_obj, arch_type, cmd, GF_START_TAP_SIZE, &env_err, &cmd_err) == 0) {
		qtee8_gf_start_res = 0;
		qtee8_gf_start_err = cmd_err;
		qtee8_gf_start_cb = qtee8_last_cb_iters;
		hakios_say("qtee8: gfus startTap(1000/10) env_err=%u cmd_err=%u r3=%#x cb=%u\n",
		    env_err, cmd_err, qtee8_rd_u32(cmd + 0x0c), qtee8_last_cb_iters);
	} else {
		qtee8_gf_start_res = -1;
		qtee8_gf_start_err = cmd_err;
		qtee8_gf_start_cb = qtee8_last_cb_iters;
	}
	qtee8_trace_cbs = false;
	return app_obj;
}

static void
qtee8_probe_load_gfus_locked(void)
{
	if (qtee8_compat_loader == QTEE8_OBJ_NULL) {
		hakios_say("qtee8: gfus_v1 load skipped (compat loader unavailable)\n");
		return;
	}
	uint8_t *mdt = NULL;
	uint64_t mdt_sz = 0;
	bool mdt_owned = false;
	if (!qtee8_fw_read_alloc(POPSICLE_FP_TA_NAME ".mdt", &mdt, &mdt_sz, &mdt_owned)) {
		hakios_say("qtee8: fw/%s.mdt not found (stage it in /fw/ to test loadFromRegion)\n",
		    POPSICLE_FP_TA_NAME);
		return;
	}
	uint32_t arch = 2u;
	size_t total = 0;
	int merr = qtee8_mbn_measure(mdt, (size_t)mdt_sz, &arch, NULL, &total);
	if (merr != 0) {
		hakios_say("qtee8: %s.mdt invalid (err=%d sz=%llu)\n",
		    POPSICLE_FP_TA_NAME, merr, (unsigned long long)mdt_sz);
		if (mdt_owned) {
			kfree_data(mdt, (size_t)mdt_sz);
		}
		return;
	}
	struct qtee8_dyn_region *r = &qtee8_dyn_regions[0];
	if (!r->used) {
		if (qtee8_shm_alloc(&r->shm, total) != 0) {
			if (mdt_owned) {
				kfree_data(mdt, (size_t)mdt_sz);
			}
			hakios_say("qtee8: gfus_v1 shm alloc (%zu B) failed\n", total);
			return;
		}
		uint32_t loaded_mask = 0, skipped_mask = 0;
		int perr = qtee8_mbn_populate(mdt, (size_t)mdt_sz, r->shm.va, r->shm.size,
		    qtee8_read_seg_cb, __DECONST(char *, POPSICLE_FP_TA_NAME),
		    &loaded_mask, &skipped_mask);
		if (perr != 0) {
			hakios_say("qtee8: gfus_v1 populate failed (err=%d)\n", perr);
			if (mdt_owned) {
				kfree_data(mdt, (size_t)mdt_sz);
			}
			return;
		}
		FlushPoC_DcacheRegion((vm_offset_t)r->shm.va, r->shm.size);
		qtee8_gf_ld_mask = loaded_mask;
		qtee8_gf_sk_mask = skipped_mask;
		r->used = true;
		strlcpy(r->fw_base, POPSICLE_FP_TA_NAME, sizeof(r->fw_base));
		r->arch_type = arch;
		r->image_len = total;
		r->mem_rgn_handle = QTEE8_HANDLE_MAKE_LOCAL(QTEE8_MEM_RGN_SRVR_ID, QTEE8_DYN_RGN_OBJID_BASE);
		r->mem_map_handle = QTEE8_HANDLE_MAKE_LOCAL(QTEE8_MEM_MAP_SRVR_ID, QTEE8_DYN_RGN_OBJID_BASE);
		hakios_say("qtee8: assembled %s MBN (%zu B, loaded=%#x skipped=%#x pa=%#llx)\n",
		    POPSICLE_FP_TA_NAME, total, loaded_mask, skipped_mask, (unsigned long long)r->shm.pa);
	}
	if (mdt_owned) {
		kfree_data(mdt, (size_t)mdt_sz);
	}

	/* Pre-allocate gfus command buffer BEFORE loadFromRegion so ShmBridge creation does not race TA runtime. */
	if (qtee8_probe_level >= 3 && !qtee8_gf_cmd_rgn.used) {
		if (qtee8_shm_alloc(&qtee8_gf_cmd_rgn.shm, GF_QSEE_SHARED_BUF_SIZE) == 0) {
			qtee8_dyn_regions[1].used = true;
			qtee8_dyn_regions[1].shm = qtee8_gf_cmd_rgn.shm;
			qtee8_dyn_regions[1].mem_rgn_handle =
			    QTEE8_HANDLE_MAKE_LOCAL(QTEE8_MEM_RGN_SRVR_ID, QTEE8_DYN_RGN_OBJID_BASE + 1u);
			qtee8_dyn_regions[1].mem_map_handle =
			    QTEE8_HANDLE_MAKE_LOCAL(QTEE8_MEM_MAP_SRVR_ID, QTEE8_DYN_RGN_OBJID_BASE + 1u);
			qtee8_gf_cmd_rgn = qtee8_dyn_regions[1];
			hakios_say("qtee8: pre-allocated gfus cmd rgn pa=%#llx sz=%zu reg=%u\n",
			    (unsigned long long)qtee8_gf_cmd_rgn.shm.pa,
			    qtee8_gf_cmd_rgn.shm.size,
			    qtee8_gf_cmd_rgn.shm.registered ? 1u : 0u);
		}
	}

	/* Exp E: Check if "fingerprint", "fpapp", or "gfus_v1" are known/builtin via OP_LOOKUP. */
	{
		const char *names[3] = { "fingerprint", "fpapp", "gfus_v1" };
		for (int i = 0; i < 3; i++) {
			uint32_t fp_arch = 0, fp_obj = QTEE8_OBJ_NULL;
			struct qtee8_buf_arg lbi = { .ptr = __DECONST(char *, names[i]), .size = strlen(names[i]) };
			struct qtee8_buf_arg lbo = { .ptr = &fp_arch, .size = sizeof(fp_arch) };
			int32_t lres = -1;
			int le = qtee8_invoke(qtee8_compat_loader, QTEE8_COMPAT_LOADER_OP_LOOKUP,
			    &lbi, 1, &lbo, 1, NULL, 0, &fp_obj, 1, &lres);
			if (i == 0) {
				qtee8_lk_e = le;
				qtee8_lk_res = lres;
			} else if (i == 1) {
				qtee8_fpapp_res = (le == 0) ? lres : -le;
			} else {
				qtee8_gf_lk2_res = (le == 0) ? lres : -le;
			}
			if (le == 0 && lres == QTEE8_OBJ_OK && fp_obj != QTEE8_OBJ_NULL) {
				int32_t cres = 0;
				(void)qtee8_invoke(fp_obj, QTEE8_COMPAT_APP_OP_DISCONNECT, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &cres);
				(void)qtee8_invoke(fp_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &cres);
			}
		}
	}
	qtee8_gf_lreg = (r->shm.registered ? 1u : 0u) | (qtee8_gf_cmd_rgn.shm.registered ? 2u : 0u);

	const char *ta_name = "fingerprint"; /* gfus_v1.b02 metadata: n=fingerprint */
	uint32_t app_obj = QTEE8_OBJ_NULL;
	struct qtee8_buf_arg bi = { .ptr = __DECONST(char *, ta_name), .size = strlen(ta_name) };
	uint32_t oi = r->mem_rgn_handle;
	int32_t res = -1;
	int e = qtee8_invoke(qtee8_compat_loader, QTEE8_COMPAT_LOADER_OP_REGION,
	    &bi, 1, NULL, 0, &oi, 1, &app_obj, 1, &res);
	qtee8_gf_load_e = e;
	qtee8_gf_load_res = res;
	qtee8_gf_load_cb = qtee8_last_cb_iters;
	if (e == 0 && res == QTEE8_OBJ_OK && app_obj != QTEE8_OBJ_NULL) {
		qtee8_last_ta_obj = app_obj;
		/* Liveness check BEFORE any OP_SEND: OP_RETAIN distinguishes load-time death vs send-time death. */
		int32_t rres = -1;
		int re = qtee8_invoke(app_obj, QTEE8_OP_RETAIN, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &rres);
		qtee8_gf_ret_e = re;
		qtee8_gf_ret_res = rres;
		if (re == 0 && rres == QTEE8_OBJ_OK) {
			int32_t relres = 0;
			(void)qtee8_invoke(app_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &relres);
		}
		/* Check if TA is alive in QTEE registry immediately AFTER loadFromRegion (before OP_SEND). */
		{
			uint32_t pa = 0, po = QTEE8_OBJ_NULL;
			struct qtee8_buf_arg pbi = { .ptr = __DECONST(char *, ta_name), .size = strlen(ta_name) };
			struct qtee8_buf_arg pbo = { .ptr = &pa, .size = sizeof(pa) };
			int32_t pres = -1;
			int pe = qtee8_invoke(qtee8_compat_loader, QTEE8_COMPAT_LOADER_OP_LOOKUP,
			    &pbi, 1, &pbo, 1, NULL, 0, &po, 1, &pres);
			qtee8_gf_lk_post = (pe == 0) ? pres : -pe;
			qtee8_gf_lk_arch = pa;
			if (pe == 0 && pres == QTEE8_OBJ_OK && po != QTEE8_OBJ_NULL) {
				/* r43 Control B: do NOT send uninitialized Exp H (cmd_buf_addr=0) before first modified-cmd shot. */
				qtee8_po_se1 = 0xffffu;
				qtee8_po_se0 = 0xffffu;
				qtee8_po_mod = 0xffffu;
				/* r43/r44 Control B: keep cold-load TA untouched before first modified-cmd shot (no OP_DISCONNECT). */
				int32_t cres = 0;
				(void)qtee8_invoke(po, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &cres);
			}
		}
		hakios_say("qtee8: loadFromRegion(%s) SUCCEEDED (obj=%u cb=%u ret=%d/%d rpmb_blk=%llu fs_blk=%llu time=%llu)\n",
		    ta_name, app_obj, qtee8_gf_load_cb, re, rres,
		    (unsigned long long)qtee8_stats.rpmb_blocked,
		    (unsigned long long)qtee8_stats.fs_blocked,
		    (unsigned long long)qtee8_stats.time_ops);
		if (qtee8_probe_level >= 3) {
			app_obj = qtee8_probe_gfus_ro_cmds_locked(r, app_obj, r->arch_type);
			/* Check if TA is still in QTEE registry AFTER OP_SEND attempts (before unload). */
			uint32_t pa = 0, po = QTEE8_OBJ_NULL;
			struct qtee8_buf_arg pbi = { .ptr = __DECONST(char *, ta_name), .size = strlen(ta_name) };
			struct qtee8_buf_arg pbo = { .ptr = &pa, .size = sizeof(pa) };
			int32_t pres = -1;
			int pe = qtee8_invoke(qtee8_compat_loader, QTEE8_COMPAT_LOADER_OP_LOOKUP,
			    &pbi, 1, &pbo, 1, NULL, 0, &po, 1, &pres);
			qtee8_gf_lk_after = (pe == 0) ? pres : -pe;
			if (pe == 0 && pres == QTEE8_OBJ_OK && po != QTEE8_OBJ_NULL) {
				int32_t cres = 0;
				(void)qtee8_invoke(po, QTEE8_COMPAT_APP_OP_DISCONNECT, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &cres);
				(void)qtee8_invoke(po, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &cres);
			}
		}
		/* Immediately unload after probe to stay side-effect free. */
		if (app_obj != QTEE8_OBJ_NULL) {
			int32_t ures = -1;
			(void)qtee8_invoke(app_obj, QTEE8_COMPAT_APP_OP_UNLOAD, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &ures);
			qtee8_gf_ures = ures;
			int32_t rel2 = 0;
			(void)qtee8_invoke(app_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &rel2);
			hakios_say("qtee8: unloaded %s probe handle (ures=%d)\n", ta_name, ures);
		}
		/* Exp F: A/B test loadFromRegion("gfus_v1") vs "fingerprint" if primary OP_SEND defuncted. */
		if (qtee8_probe_level >= 3 && qtee8_gf_ver_res != 0) {
			const char *alt_name = POPSICLE_FP_TA_NAME; /* "gfus_v1" */
			uint32_t alt_obj = QTEE8_OBJ_NULL;
			struct qtee8_buf_arg abi = { .ptr = __DECONST(char *, alt_name), .size = strlen(alt_name) };
			uint32_t aoi = r->mem_rgn_handle;
			int32_t ares = -1;
			int ae = qtee8_invoke(qtee8_compat_loader, QTEE8_COMPAT_LOADER_OP_REGION,
			    &abi, 1, NULL, 0, &aoi, 1, &alt_obj, 1, &ares);
			qtee8_gf_alt_ld = (ae == 0) ? ares : -ae;
			if (ae == 0 && ares == QTEE8_OBJ_OK && alt_obj != QTEE8_OBJ_NULL) {
				uint8_t acmd[GF_GET_VERSION_SIZE];
				uint32_t aenv = 0, acerr = 0;
				qtee8_gf_cmd_encode(acmd, GF_GET_VERSION_SIZE, GF_TARGET_DEBUG, GF_CMD_GET_VERSION);
				if (qtee8_send_gf_cmd_locked(alt_obj, r->arch_type, acmd, GF_GET_VERSION_SIZE, &aenv, &acerr) == 0) {
					qtee8_gf_alt_se = 0u;
				} else {
					qtee8_gf_alt_se = acerr;
				}
				int32_t aures = 0;
				(void)qtee8_invoke(alt_obj, QTEE8_COMPAT_APP_OP_UNLOAD, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &aures);
				(void)qtee8_invoke(alt_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &aures);
			}
		}
		/* Exp G: Native CAppLoader (UID 3) loadFromRegion + IAppController_getAppObject to surface raw TA init error. */
		if (qtee8_probe_level >= 3 && qtee8_gf_ver_res != 0) {
			uint32_t al_obj = QTEE8_OBJ_NULL;
			int aoe = qtee8_client_env_open(QTEE8_UID_APPLOADER, &al_obj);
			qtee8_al_open = aoe;
			if (aoe == 0 && al_obj != QTEE8_OBJ_NULL) {
				uint32_t ctrl_obj = QTEE8_OBJ_NULL;
				uint32_t loi = r->mem_rgn_handle;
				int32_t lres = -1;
				int le = qtee8_invoke(al_obj, QTEE8_APPLOADER_OP_REGION,
				    NULL, 0, NULL, 0, &loi, 1, &ctrl_obj, 1, &lres);
				qtee8_al_load = (le == 0) ? lres : -le;
				if (le == 0 && lres == QTEE8_OBJ_OK && ctrl_obj != QTEE8_OBJ_NULL) {
					uint32_t ta_obj = QTEE8_OBJ_NULL;
					int32_t gres = -1;
					int ge = qtee8_invoke(ctrl_obj, QTEE8_APPCTRL_OP_GET_OBJ,
					    NULL, 0, NULL, 0, NULL, 0, &ta_obj, 1, &gres);
					qtee8_al_get = (ge == 0) ? gres : -ge;
					/* Exp L: Probe IAppController_openSession (op=0) on gfus_v1 to surface GP/TA init error. */
					{
						uint32_t cancel = 0, method = 0, cdata = 0, ptypes = 0, ret_orig = 0, sess_obj = QTEE8_OBJ_NULL;
						uint8_t empty[16] = { 0 };
						struct qtee8_buf_arg osbi[6] = {
							{ .ptr = &cancel, .size = sizeof(cancel) },
							{ .ptr = &method, .size = sizeof(method) },
							{ .ptr = &cdata, .size = sizeof(cdata) },
							{ .ptr = &ptypes, .size = sizeof(ptypes) },
							{ .ptr = empty, .size = sizeof(empty) },
							{ .ptr = empty, .size = sizeof(empty) },
						};
						struct qtee8_buf_arg osbo[2] = {
							{ .ptr = empty, .size = sizeof(empty) },
							{ .ptr = &ret_orig, .size = sizeof(ret_orig) },
						};
						int32_t osres = -1;
						int ose = qtee8_invoke(ctrl_obj, 0u, osbi, 6, osbo, 2, NULL, 0, &sess_obj, 1, &osres);
						qtee8_al_os = (ose == 0) ? osres : -ose;
						if (sess_obj != QTEE8_OBJ_NULL) {
							int32_t stmp = 0;
							(void)qtee8_invoke(sess_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &stmp);
						}
					}
					int32_t tmp = 0;
					if (ta_obj != QTEE8_OBJ_NULL) {
						(void)qtee8_invoke(ta_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tmp);
					}
					(void)qtee8_invoke(ctrl_obj, QTEE8_APPCTRL_OP_UNLOAD, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tmp);
					(void)qtee8_invoke(ctrl_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tmp);
				}
				int32_t tmp = 0;
				(void)qtee8_invoke(al_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tmp);
			}
		}
		/* Exp J: Control test with small Qualcomm TA /fw/fpapp.mdt if staged on root volume. */
		if (qtee8_probe_level >= 3 && qtee8_gf_ver_res != 0) {
			uint8_t *fmdt = NULL;
			uint64_t fmdt_sz = 0;
			bool fmdt_owned = false;
			if (qtee8_fw_read_alloc("fpapp.mdt", &fmdt, &fmdt_sz, &fmdt_owned)) {
				uint32_t farch = 2u;
				size_t ftot = 0;
				if (qtee8_mbn_measure(fmdt, (size_t)fmdt_sz, &farch, NULL, &ftot) == 0) {
					struct qtee8_dyn_region *fr = &qtee8_dyn_regions[2];
					if (!fr->used && qtee8_shm_alloc(&fr->shm, ftot) == 0) {
						if (qtee8_mbn_populate(fmdt, (size_t)fmdt_sz, fr->shm.va, fr->shm.size,
						    qtee8_read_seg_cb, __DECONST(char *, "fpapp"), NULL, NULL) == 0) {
							FlushPoC_DcacheRegion((vm_offset_t)fr->shm.va, fr->shm.size);
							fr->used = true;
							strlcpy(fr->fw_base, "fpapp", sizeof(fr->fw_base));
							fr->arch_type = farch;
							fr->image_len = ftot;
							fr->mem_rgn_handle = QTEE8_HANDLE_MAKE_LOCAL(QTEE8_MEM_RGN_SRVR_ID, QTEE8_DYN_RGN_OBJID_BASE + 2u);
							fr->mem_map_handle = QTEE8_HANDLE_MAKE_LOCAL(QTEE8_MEM_MAP_SRVR_ID, QTEE8_DYN_RGN_OBJID_BASE + 2u);
						}
					}
					if (fr->used) {
						const char *fn = "fpapp";
						uint32_t fo = QTEE8_OBJ_NULL;
						struct qtee8_buf_arg fbi = { .ptr = __DECONST(char *, fn), .size = 5u };
						uint32_t foi = fr->mem_rgn_handle;
						int32_t flres = -1;
						int fle = qtee8_invoke(qtee8_compat_loader, QTEE8_COMPAT_LOADER_OP_REGION,
						    &fbi, 1, NULL, 0, &foi, 1, &fo, 1, &flres);
						qtee8_fa_ld = (fle == 0) ? flres : -fle;
						if (fle == 0 && flres == QTEE8_OBJ_OK && fo != QTEE8_OBJ_NULL) {
							uint8_t freq[64] = { 0 }, frsp[64] = { 0 }, fecho[64] = { 0 }, fout[64] = { 0 };
							uint32_t fi64 = 1u;
							qtee8_wr_u64(freq + 8u, 4ULL); /* cmd 4 = read chip id */
							qtee8_wr_u32(freq + 16u, 64u);
							struct qtee8_buf_arg sbi[4] = {
								{ .ptr = freq, .size = sizeof(freq) },
								{ .ptr = frsp, .size = sizeof(frsp) },
								{ .ptr = NULL, .size = 0 },
								{ .ptr = &fi64, .size = sizeof(fi64) },
							};
							struct qtee8_buf_arg sbo[2] = {
								{ .ptr = fecho, .size = sizeof(fecho) },
								{ .ptr = fout, .size = sizeof(fout) },
							};
							uint32_t soi[4] = { QTEE8_OBJ_NULL, QTEE8_OBJ_NULL, QTEE8_OBJ_NULL, QTEE8_OBJ_NULL };
							int32_t fsres = -1;
							int fse = qtee8_invoke(fo, QTEE8_COMPAT_APP_OP_SEND, sbi, 4, sbo, 2, soi, 4, NULL, 0, &fsres);
							qtee8_fa_se = (((uint32_t)fse & 0xffffu) << 16) | ((uint32_t)fsres & 0xffffu);
							qtee8_fa_r0 = qtee8_rd_u32(fout);
							qtee8_fa_r1 = qtee8_rd_u32(fout + 4u);
							/* Exp J2 (read-only): fpapp cmd=1 (fp_read_chip_id_goodix, byte[0]=4) via QTEE SPI. */
							{
								uint8_t greq[64] = { 0 }, grsp[64] = { 0 }, gecho[64] = { 0 }, gout[64] = { 0 };
								greq[0] = 4u; /* Goodix chip-ID read length (4 bytes) */
								qtee8_wr_u64(greq + 8u, 1ULL); /* cmd 1 = fp_read_chip_id_goodix */
								qtee8_wr_u32(greq + 16u, 64u);
								struct qtee8_buf_arg gbi[4] = {
									{ .ptr = greq, .size = sizeof(greq) },
									{ .ptr = grsp, .size = sizeof(grsp) },
									{ .ptr = NULL, .size = 0 },
									{ .ptr = &fi64, .size = sizeof(fi64) },
								};
								struct qtee8_buf_arg gbo[2] = {
									{ .ptr = gecho, .size = sizeof(gecho) },
									{ .ptr = gout, .size = sizeof(gout) },
								};
								int32_t gsres = -1;
								int gse = qtee8_invoke(fo, QTEE8_COMPAT_APP_OP_SEND, gbi, 4, gbo, 2, soi, 4, NULL, 0, &gsres);
								qtee8_fg_se = (((uint32_t)gse & 0xffffu) << 16) | ((uint32_t)gsres & 0xffffu);
								qtee8_fg_id = qtee8_rd_u64(gout + 24u);
								qtee8_fg_found = qtee8_rd_u32(gout + 32u);
								hakios_say("qtee8: fpapp goodix chip_id: se=%#x found=%u chip_id=%#llx\n",
								    qtee8_fg_se, qtee8_fg_found, (unsigned long long)qtee8_fg_id);
							}
							/* r43/r44 Control A (read-only): test MEM_RGN + offsets={0x20,0,0,0} modified-cmd on healthy fpapp. */
							if (qtee8_gf_cmd_rgn.used) {
								bzero(qtee8_gf_cmd_rgn.shm.va, qtee8_gf_cmd_rgn.shm.size);
								FlushPoC_DcacheRegion((vm_offset_t)qtee8_gf_cmd_rgn.shm.va, qtee8_gf_cmd_rgn.shm.size);
								uint8_t mreq[64] = { 0 }, mrsp[64] = { 0 }, mecho[64] = { 0 }, mout[64] = { 0 };
								uint32_t moffs[4] = { 0x20u, 0u, 0u, 0u };
								mreq[0] = 4u;
								qtee8_wr_u64(mreq + 8u, 1ULL);
								qtee8_wr_u32(mreq + 16u, 64u);
								struct qtee8_buf_arg mbi[4] = {
									{ .ptr = mreq, .size = sizeof(mreq) },
									{ .ptr = mrsp, .size = sizeof(mrsp) },
									{ .ptr = moffs, .size = sizeof(moffs) },
									{ .ptr = &fi64, .size = sizeof(fi64) },
								};
								struct qtee8_buf_arg mbo[2] = {
									{ .ptr = mecho, .size = sizeof(mecho) },
									{ .ptr = mout, .size = sizeof(mout) },
								};
								uint32_t moi[4] = { qtee8_gf_cmd_rgn.mem_rgn_handle, QTEE8_OBJ_NULL, QTEE8_OBJ_NULL, QTEE8_OBJ_NULL };
								int32_t mres = -1;
								qtee8_trace_cbs = true;
								qtee8_trace_cb_n = 0;
								int me = qtee8_invoke(fo, QTEE8_COMPAT_APP_OP_SEND, mbi, 4, mbo, 2, moi, 4, NULL, 0, &mres);
								qtee8_trace_cbs = false;
								hakios_say("qtee8: ControlA fpapp mod_cmd: e=%d res=%d cb=%u found=%u id=%#llx echo20=%#llx\n",
								    me, mres, qtee8_last_cb_iters,
								    qtee8_rd_u32(mout + 32u), (unsigned long long)qtee8_rd_u64(mout + 24u),
								    (unsigned long long)qtee8_rd_u64(mecho + 0x20u));
								/* Control A0: confirm QTEE patches offset 0x00 (needed by gfus_v1 0xfb08). */
								{
									uint8_t m0req[64] = { 0 }, m0rsp[64] = { 0 }, m0echo[64] = { 0 }, m0out[64] = { 0 };
									uint32_t m0offs[4] = { 0u, 0u, 0u, 0u };
									m0req[0] = 4u;
									qtee8_wr_u64(m0req + 8u, 1ULL);
									qtee8_wr_u32(m0req + 16u, 64u);
									struct qtee8_buf_arg m0bi[4] = {
										{ .ptr = m0req, .size = sizeof(m0req) },
										{ .ptr = m0rsp, .size = sizeof(m0rsp) },
										{ .ptr = m0offs, .size = sizeof(m0offs) },
										{ .ptr = &fi64, .size = sizeof(fi64) },
									};
									struct qtee8_buf_arg m0bo[2] = {
										{ .ptr = m0echo, .size = sizeof(m0echo) },
										{ .ptr = m0out, .size = sizeof(m0out) },
									};
									int32_t m0res = -1;
									int m0e = qtee8_invoke(fo, QTEE8_COMPAT_APP_OP_SEND, m0bi, 4, m0bo, 2, moi, 4, NULL, 0, &m0res);
									hakios_say("qtee8: ControlA0 fpapp off0: e=%d res=%d cb=%u echo00=%#llx echo20=%#llx\n",
									    m0e, m0res, qtee8_last_cb_iters,
									    (unsigned long long)qtee8_rd_u64(m0echo + 0x00u),
									    (unsigned long long)qtee8_rd_u64(m0echo + 0x20u));
								}
							}
							int32_t tmp = 0;
							(void)qtee8_invoke(fo, QTEE8_COMPAT_APP_OP_UNLOAD, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tmp);
							(void)qtee8_invoke(fo, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tmp);
						}
						/* Exp K2: Native CAppLoader (UID 3) control test on fpapp vs gfus_v1 al=0/0/2. */
						{
							uint32_t fal_obj = QTEE8_OBJ_NULL;
							if (qtee8_client_env_open(QTEE8_UID_APPLOADER, &fal_obj) == 0 && fal_obj != QTEE8_OBJ_NULL) {
								uint32_t fctrl = QTEE8_OBJ_NULL;
								uint32_t floi = fr->mem_rgn_handle;
								int32_t flr = -1;
								int fle2 = qtee8_invoke(fal_obj, QTEE8_APPLOADER_OP_REGION,
								    NULL, 0, NULL, 0, &floi, 1, &fctrl, 1, &flr);
								qtee8_fal_load = (fle2 == 0) ? flr : -fle2;
								if (fle2 == 0 && flr == QTEE8_OBJ_OK && fctrl != QTEE8_OBJ_NULL) {
									uint32_t fto = QTEE8_OBJ_NULL;
									int32_t fgr = -1;
									int fge = qtee8_invoke(fctrl, QTEE8_APPCTRL_OP_GET_OBJ,
									    NULL, 0, NULL, 0, NULL, 0, &fto, 1, &fgr);
									qtee8_fal_get = (fge == 0) ? fgr : -fge;
									int32_t ftmp = 0;
									if (fto != QTEE8_OBJ_NULL) {
										(void)qtee8_invoke(fto, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &ftmp);
									}
									(void)qtee8_invoke(fctrl, QTEE8_APPCTRL_OP_UNLOAD, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &ftmp);
									(void)qtee8_invoke(fctrl, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &ftmp);
								}
								int32_t ftmp = 0;
								(void)qtee8_invoke(fal_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &ftmp);
							}
						}
					}
				}
				if (fmdt_owned) {
					kfree_data(fmdt, (size_t)fmdt_sz);
				}
			}
		}
		/* Exp K1: Test gfus_v1 with a 1 MiB shared command buffer matching ta_acceptBufSize=0x100000. */
		if (qtee8_probe_level >= 3 && qtee8_gf_ver_res != 0) {
			struct qtee8_dyn_region *kr = &qtee8_dyn_regions[3];
			if (!kr->used && qtee8_shm_alloc(&kr->shm, 0x100000u) == 0) {
				kr->used = true;
				kr->mem_rgn_handle = QTEE8_HANDLE_MAKE_LOCAL(QTEE8_MEM_RGN_SRVR_ID, QTEE8_DYN_RGN_OBJID_BASE + 3u);
				kr->mem_map_handle = QTEE8_HANDLE_MAKE_LOCAL(QTEE8_MEM_MAP_SRVR_ID, QTEE8_DYN_RGN_OBJID_BASE + 3u);
			}
			if (kr->used) {
				uint32_t kobj = qtee8_fresh_load_gfus_locked(r, QTEE8_OBJ_NULL);
				if (kobj != QTEE8_OBJ_NULL) {
					uint8_t kcmd[GF_GET_VERSION_SIZE];
					qtee8_gf_cmd_encode(kcmd, sizeof(kcmd), GF_TARGET_DEBUG, GF_CMD_GET_VERSION);
					bzero(kr->shm.va, kr->shm.size);
					memcpy(kr->shm.va, kcmd, sizeof(kcmd));
					FlushPoC_DcacheRegion((vm_offset_t)kr->shm.va, kr->shm.size);
					uint8_t kreq[GF_QSEE_ENVELOPE_SIZE], kecho[GF_QSEE_ENVELOPE_SIZE];
					uint8_t krsp[GF_QSEE_ENVELOPE_SIZE], kout[GF_QSEE_ENVELOPE_SIZE];
					qtee8_gf_envelope_encode(kreq, sizeof(kcmd), ++qtee8_gf_seq, 0ULL, 0u, 0u, 0u); /* dsp_buf_len=0 */
					bzero(kecho, sizeof(kecho)); bzero(krsp, sizeof(krsp)); bzero(kout, sizeof(kout));
					uint32_t koffs[4] = { GF_QSEE_CMD_BUF_OFFSET, 0u, 0u, 0u };
					uint32_t ki64 = 1u;
					struct qtee8_buf_arg kbi[4] = {
						{ .ptr = kreq, .size = sizeof(kreq) },
						{ .ptr = krsp, .size = sizeof(krsp) },
						{ .ptr = koffs, .size = sizeof(koffs) },
						{ .ptr = &ki64, .size = sizeof(ki64) },
					};
					struct qtee8_buf_arg kbo[2] = {
						{ .ptr = kecho, .size = sizeof(kecho) },
						{ .ptr = kout, .size = sizeof(kout) },
					};
					uint32_t koi[4] = { kr->mem_rgn_handle, QTEE8_OBJ_NULL, QTEE8_OBJ_NULL, QTEE8_OBJ_NULL };
					int32_t kres = -1;
					int ke = qtee8_invoke(kobj, QTEE8_COMPAT_APP_OP_SEND, kbi, 4, kbo, 2, koi, 4, NULL, 0, &kres);
					qtee8_k1_cb = qtee8_last_cb_iters;
					qtee8_k1_err = (((uint32_t)ke & 0xffffu) << 16) | ((uint32_t)kres & 0xffffu);
					int32_t ktmp = 0;
					(void)qtee8_invoke(kobj, QTEE8_COMPAT_APP_OP_UNLOAD, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &ktmp);
					(void)qtee8_invoke(kobj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &ktmp);
				}
			}
		}
		/* Exp L1 (read-only): probe CAppClient (UID 24) getAppObject("fingerprint") and
		 * CQSEEComCompatAppLoader OP_LOAD_BUFFER (op 1) on small fpapp to verify op 1 wire format. */
		if (qtee8_probe_level >= 3 && qtee8_gf_ver_res != 0) {
			uint32_t ac_obj = QTEE8_OBJ_NULL;
			int ace = qtee8_client_env_open(24u /* CAppClient_UID */, &ac_obj);
			qtee8_l1_open = (ace == 0) ? 0 : -ace;
			if (ace == 0 && ac_obj != QTEE8_OBJ_NULL) {
				uint32_t tmp_ta = QTEE8_OBJ_NULL;
				struct qtee8_buf_arg acbi = { .ptr = __DECONST(char *, "fingerprint"), .size = 11u };
				int32_t acres = -1;
				int ge = qtee8_invoke(ac_obj, 0u /* IAppClient_getAppObject */,
				    &acbi, 1, NULL, 0, NULL, 0, &tmp_ta, 1, &acres);
				qtee8_l1_get = (ge == 0) ? acres : -ge;
				int32_t rel = 0;
				if (tmp_ta != QTEE8_OBJ_NULL) {
					(void)qtee8_invoke(tmp_ta, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &rel);
				}
				(void)qtee8_invoke(ac_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &rel);
			}
			struct qtee8_dyn_region *fr = &qtee8_dyn_regions[2];
			if (fr->used && fr->shm.va != NULL && fr->image_len > 0 && fr->image_len <= 131072u) {
				uint32_t bo_obj = QTEE8_OBJ_NULL;
				struct qtee8_buf_arg bbi[2] = {
					{ .ptr = __DECONST(char *, "fpapp"), .size = 5u },
					{ .ptr = fr->shm.va, .size = fr->image_len },
				};
				int32_t bres = -1;
				int be = qtee8_invoke(qtee8_compat_loader, QTEE8_COMPAT_LOADER_OP_BUFFER,
				    bbi, 2, NULL, 0, NULL, 0, &bo_obj, 1, &bres);
				qtee8_l1_buf = (be == 0) ? bres : -be;
				if (bo_obj != QTEE8_OBJ_NULL) {
					int32_t rel = 0;
					(void)qtee8_invoke(bo_obj, QTEE8_COMPAT_APP_OP_UNLOAD, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &rel);
					(void)qtee8_invoke(bo_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &rel);
				}
			}
		}
	} else {
		hakios_say("qtee8: loadFromRegion(%s) failed (e=%d res=%d obj=%u rpmb_blk=%llu fs_blk=%llu time=%llu)\n",
		    ta_name, e, res, app_obj,
		    (unsigned long long)qtee8_stats.rpmb_blocked,
		    (unsigned long long)qtee8_stats.fs_blocked,
		    (unsigned long long)qtee8_stats.time_ops);
	}
}

/* ---- r70: allowlisted, root-only, gfus_probe=3-gated SSH probe control ---- */
static uint32_t qtee8_ctl_obj = QTEE8_OBJ_NULL;
static bool qtee8_ctl_ready;
static bool qtee8_ctl_vdd33;
static bool qtee8_ctl_vdd18;
static uint32_t qtee8_ctl_saved_cfg;
static uint32_t qtee8_ctl_saved_io;

static bool
qtee8_ctl_cmd_allowed(uint32_t target, uint32_t cmd_id, uint32_t len)
{
	if (len > 512u || (len & 3u) != 0u) {
		return false;
	}
	switch (target) {
	case GF_TARGET_BASE:
		if (cmd_id == 2u) {
			return len >= 0x20u && len <= 0x100u;
		}
		if (cmd_id == GF_CMD_START_TAP) {
			return len >= 0x20u && len <= 0x120u;
		}
		return false;
	case GF_TARGET_SENSOR:
		if (cmd_id == 0u || cmd_id == GF_CMD_SENSOR_DETECT || cmd_id == GF_CMD_HW_RESET) {
			return len >= 0x20u && len <= 0x100u;
		}
		if (cmd_id == GF_CMD_US_SENSOR_INIT) {
			return len >= 0x104u && len <= 0x200u;
		}
		return false;
	case GF_TARGET_TEST:
		return cmd_id == GF_CMD_SPI_TEST && len >= 0x20u && len <= 0x100u;
	case GF_TARGET_DEBUG:
		return cmd_id == GF_CMD_GET_VERSION && len >= 0x20u && len <= 0x1f0u;
	default:
		return false;
	}
}

static bool
qtee8_ctl_parse_u32(const char *s, uint32_t *out, const char **endp)
{
	uint64_t val = 0;
	uint32_t base = 10u;
	const char *p = s;

	while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') {
		p++;
	}
	if (*p == '\0') {
		return false;
	}
	if (p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) {
		base = 16u;
		p += 2;
	}
	if (*p == '\0') {
		return false;
	}
	while (*p != '\0') {
		uint32_t d;
		if (*p >= '0' && *p <= '9') {
			d = (uint32_t)(*p - '0');
		} else if (base == 16u && *p >= 'a' && *p <= 'f') {
			d = (uint32_t)(*p - 'a' + 10);
		} else if (base == 16u && *p >= 'A' && *p <= 'F') {
			d = (uint32_t)(*p - 'A' + 10);
		} else {
			break;
		}
		if (d >= base) {
			return false;
		}
		val = val * base + d;
		if (val > 0xffffffffULL) {
			return false;
		}
		p++;
	}
	*out = (uint32_t)val;
	if (endp != NULL) {
		*endp = p;
	}
	return true;
}

static void
qtee8_ctl_close_locked(void)
{
	if (qtee8_ctl_obj != QTEE8_OBJ_NULL) {
		int32_t ures = 0;
		(void)qtee8_invoke(qtee8_ctl_obj, QTEE8_COMPAT_APP_OP_UNLOAD, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &ures);
		(void)qtee8_invoke(qtee8_ctl_obj, QTEE8_OP_RELEASE, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &ures);
		hakios_say("qtee8: ctl close unloaded obj=%u ures=%d\n", qtee8_ctl_obj, ures);
		qtee8_ctl_obj = QTEE8_OBJ_NULL;
	}
	if (qtee8_ctl_vdd18) {
		qtee8_fp_vdd18_restore(qtee8_ctl_saved_cfg, qtee8_ctl_saved_io);
		qtee8_ctl_vdd18 = false;
	}
	if (qtee8_ctl_vdd33) {
		IOSleep(5);
		(void)qtee8_fp_vdd33_set(false);
		qtee8_ctl_vdd33 = false;
	}
}

static int
qtee8_ctl_exec_locked(const char *arg)
{
	while (*arg == ' ' || *arg == '\t' || *arg == '\r' || *arg == '\n') {
		arg++;
	}
	if (strcmp(arg, "clear") == 0) {
		while (__sync_lock_test_and_set(&qtee8_fp_log_lock, 1u) != 0u) {
			__asm__ volatile ("yield" ::: "memory");
		}
		qtee8_fp_log_len = 0u;
		qtee8_fp_log[0] = '\0';
		__sync_lock_release(&qtee8_fp_log_lock);
		hakios_say("qtee8: ctl clear ok\n");
		return 0;
	}
	if (strcmp(arg, "hw") == 0) {
		hakios_say("qtee8: ctl hw:\n");
		qtee8_log_fp_hw_state();
		return 0;
	}
	if (strcmp(arg, "close") == 0) {
		qtee8_ctl_close_locked();
		hakios_say("qtee8: ctl close ok\n");
		return 0;
	}
	if (!qtee8_ctl_ready || !qtee8_dyn_regions[0].used || !qtee8_gf_cmd_rgn.used ||
	    qtee8_compat_loader == QTEE8_OBJ_NULL) {
		hakios_say("qtee8: ctl refused: transport/MBN not ready\n");
		return EAGAIN;
	}
	if (strcmp(arg, "open") == 0) {
		if (qtee8_ctl_obj != QTEE8_OBJ_NULL) {
			hakios_say("qtee8: ctl open already obj=%u\n", qtee8_ctl_obj);
			return 0;
		}
		if (qtee8_fp_vdd33_opt) {
			qtee8_ctl_vdd33 = qtee8_fp_vdd33_set(true);
		}
		if (qtee8_fp_vdd18_opt) {
			qtee8_ctl_vdd18 = qtee8_fp_vdd18_enable(&qtee8_ctl_saved_cfg, &qtee8_ctl_saved_io);
		}
		qtee8_ctl_obj = qtee8_fresh_load_gfus_locked(&qtee8_dyn_regions[0], QTEE8_OBJ_NULL);
		if (qtee8_ctl_obj == QTEE8_OBJ_NULL) {
			qtee8_ctl_close_locked();
			hakios_say("qtee8: ctl open failed\n");
			return EIO;
		}
		hakios_say("qtee8: ctl open ok obj=%u vdd33=%d vdd18=%d\n",
		    qtee8_ctl_obj, qtee8_ctl_vdd33 ? 1 : 0, qtee8_ctl_vdd18 ? 1 : 0);
		return 0;
	}
	if (strcmp(arg, "reload") == 0) {
		qtee8_ctl_obj = qtee8_fresh_load_gfus_locked(&qtee8_dyn_regions[0], qtee8_ctl_obj);
		if (qtee8_ctl_obj == QTEE8_OBJ_NULL) {
			hakios_say("qtee8: ctl reload failed\n");
			return EIO;
		}
		hakios_say("qtee8: ctl reload ok obj=%u\n", qtee8_ctl_obj);
		return 0;
	}
	if (strncmp(arg, "cmd ", 4) == 0) {
		const char *p = arg + 4;
		uint32_t target = 0, cmd_id = 0, len = 0;
		if (!qtee8_ctl_parse_u32(p, &target, &p) ||
		    !qtee8_ctl_parse_u32(p, &cmd_id, &p) ||
		    !qtee8_ctl_parse_u32(p, &len, &p)) {
			hakios_say("qtee8: ctl cmd syntax error\n");
			return EINVAL;
		}
		if (!qtee8_ctl_cmd_allowed(target, cmd_id, len)) {
			hakios_say("qtee8: ctl cmd BLOCKED by allowlist (t=%u id=%u len=%#x)\n", target, cmd_id, len);
			return EPERM;
		}
		if (qtee8_ctl_obj == QTEE8_OBJ_NULL) {
			hakios_say("qtee8: ctl cmd requires open first\n");
			return ENOTCONN;
		}
		uint8_t cmd[512];
		qtee8_gf_cmd_encode(cmd, len, target, cmd_id);
		unsigned patches = 0;
		while (*p != '\0') {
			while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') {
				p++;
			}
			if (*p == '\0') {
				break;
			}
			if (patches >= 8u) {
				hakios_say("qtee8: ctl cmd too many patches (max 8)\n");
				return EINVAL;
			}
			uint32_t off = 0, val = 0;
			const char *eq = NULL;
			if (!qtee8_ctl_parse_u32(p, &off, &eq) || eq == NULL || *eq != '=') {
				hakios_say("qtee8: ctl cmd bad patch token\n");
				return EINVAL;
			}
			const char *after = NULL;
			if (!qtee8_ctl_parse_u32(eq + 1, &val, &after) || after == eq + 1) {
				hakios_say("qtee8: ctl cmd bad patch value\n");
				return EINVAL;
			}
			if (off < 0x0cu || (off & 3u) != 0u || off + 4u > len) {
				hakios_say("qtee8: ctl cmd patch offset %#x out of bounds (len=%#x)\n", off, len);
				return EINVAL;
			}
			cmd[off + 0u] = (uint8_t)(val & 0xffu);
			cmd[off + 1u] = (uint8_t)((val >> 8) & 0xffu);
			cmd[off + 2u] = (uint8_t)((val >> 16) & 0xffu);
			cmd[off + 3u] = (uint8_t)((val >> 24) & 0xffu);
			patches++;
			p = after;
		}
		uint32_t env_err = 0, cmd_err = 0;
		qtee8_trace_cbs = true;
		/* r87: reset the callback trace counter per ctl command (was never reset: cap 32 at L989 silenced cb[] after ~4 reprobes) */
		qtee8_trace_cb_n = 0u;
		int sr = qtee8_send_gf_cmd_locked(qtee8_ctl_obj, qtee8_dyn_regions[0].arch_type,
		    cmd, len, &env_err, &cmd_err);
		qtee8_trace_cbs = false;
		hakios_say("qtee8: ctl cmd(t=%u id=%u len=%#x patches=%u) res=%d env_err=%u cmd_err=%u r3=%#x cb=%u\n",
		    target, cmd_id, len, patches, sr, env_err, cmd_err,
		    qtee8_rd_u32(cmd + 0x0cu), qtee8_last_cb_iters);
		if (sr == 0) {
			hakios_say("qtee8: ctl raw: +0c=%#x +10=%#x +14=%#x +18=%#x +1c=%#x +20=%#x +24=%#x +28=%#x +2c=%#x\n",
			    qtee8_rd_u32(cmd + 0x0cu),
			    len >= 0x14u ? qtee8_rd_u32(cmd + 0x10u) : 0u,
			    len >= 0x18u ? qtee8_rd_u32(cmd + 0x14u) : 0u,
			    len >= 0x1cu ? qtee8_rd_u32(cmd + 0x18u) : 0u,
			    len >= 0x20u ? qtee8_rd_u32(cmd + 0x1cu) : 0u,
			    len >= 0x24u ? qtee8_rd_u32(cmd + 0x20u) : 0u,
			    len >= 0x28u ? qtee8_rd_u32(cmd + 0x24u) : 0u,
			    len >= 0x2cu ? qtee8_rd_u32(cmd + 0x28u) : 0u,
			    len >= 0x30u ? qtee8_rd_u32(cmd + 0x2cu) : 0u);
			unsigned nz = 0;
			for (uint32_t off = 0x30u; off + 4u <= len && nz < 32u; off += 4u) {
				uint32_t v = qtee8_rd_u32(cmd + off);
				if (v != 0u) {
					hakios_say("qtee8: ctl nz[+%#x]=%#x\n", off, v);
					nz++;
				}
			}
		}
		return sr == 0 ? 0 : EIO;
	}
	hakios_say("qtee8: ctl unknown verb (use: open|close|reload|hw|clear|cmd <t> <id> <len> [off=val...])\n");
	return EINVAL;
}

static int
sysctl_gfus_cmd SYSCTL_HANDLER_ARGS
{
#pragma unused(oidp, arg1, arg2)
	char buf[256];
	int error;

	buf[0] = '\0';
	error = sysctl_handle_string(oidp, buf, sizeof(buf), req);
	if (error != 0 || req->newptr == USER_ADDR_NULL) {
		return error;
	}
	char who[32] = "";
	proc_selfname(who, sizeof(who));
	if (suser(kauth_cred_get(), NULL) != 0 && strcmp(who, "hakios-diag") != 0) {
		return EPERM;
	}
	if (qtee8_probe_level < 3) {
		return EPERM;
	}
	size_t n = strlen(buf);
	while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' || buf[n - 1] == ' ' || buf[n - 1] == '\t')) {
		buf[--n] = '\0';
	}
	if (n == 0) {
		return EINVAL;
	}
	lck_mtx_lock(&qtee8_lock);
	error = qtee8_ctl_exec_locked(buf);
	lck_mtx_unlock(&qtee8_lock);
	return error;
}

SYSCTL_PROC(_kern_hakios, OID_AUTO, gfus_cmd, CTLTYPE_STRING | CTLFLAG_WR | CTLFLAG_ANYBODY | CTLFLAG_LOCKED,
    NULL, 0, sysctl_gfus_cmd, "A", "Allowlisted Goodix gfus_v1 read-only probe trigger (root or hakios-diag, gfus_probe=3)");

static void
qtee8_probe_thread(void *arg __unused, wait_result_t wr __unused)
{
	/*
	 * Wait well past early adsp/mpss TrustZone PAS bringup so an opt-in
	 * gfus_probe can never race with audio DSP or modem boot.
	 */
	IOSleep(15000);
	/* Give init a short window if /fw/ lives on the APFS root volume. */
	if (qtee8_probe_level >= 2) {
		uint64_t sz = 0;
		if (hakios_image_file("fw", POPSICLE_FP_TA_NAME ".mdt", &sz, NULL) == NULL) {
			vfs_context_t ctx = vfs_context_kernel();
			for (unsigned waited = 0; waited < 150u; waited++) {
				vnode_t vp = NULLVP;
				if (rootvnode != NULLVP &&
				    vnode_lookup("/fw/" POPSICLE_FP_TA_NAME ".mdt", 0, &vp, ctx) == 0) {
					vnode_put(vp);
					break;
				}
				IOSleep(200);
			}
		}
	}

	lck_mtx_lock(&qtee8_lock);
	int err = qtee8_setup_transport_locked();
	if (err == 0 && qtee8_probe_level >= 2) {
		/* Power sequence (DT / libgf_hal / K90): 3.3 V (L9B_E0) -> 5 ms -> 1.8 V (gpio56) -> 20 ms.
		 * Opt-in only via gfus_vdd33=1 / gfus_vdd18=1; RPMB/persist writes stay hard-blocked. */
		uint32_t vdd_saved_cfg = 0, vdd_saved_io = 0;
		hakios_say("qtee8: fp_hw_pre_power:\n");
		qtee8_log_fp_hw_state();
		bool vdd33_enabled = qtee8_fp_vdd33_opt && qtee8_fp_vdd33_set(true);
		bool vdd_enabled = qtee8_fp_vdd18_opt &&
		    qtee8_fp_vdd18_enable(&vdd_saved_cfg, &vdd_saved_io);
		qtee8_probe_km_locked();
		qtee8_probe_load_gfus_locked();
		if (vdd_enabled) {
			qtee8_fp_vdd18_restore(vdd_saved_cfg, vdd_saved_io);
		}
		if (vdd33_enabled) {
			IOSleep(5);
			(void)qtee8_fp_vdd33_set(false);
		}
		if (qtee8_probe_level >= 3 && qtee8_dyn_regions[0].used &&
		    qtee8_gf_cmd_rgn.used && qtee8_compat_loader != QTEE8_OBJ_NULL) {
			qtee8_ctl_ready = true;
			hakios_say("qtee8: ctl ready (kern.hakios.gfus_cmd enabled, root+allowlist only)\n");
		}
	}
	snprintf(qtee8_gfus_summary, sizeof(qtee8_gfus_summary),
	    "lvl=%d lm=%#x km=%d/%d/se=%#x lk=%d/%d/p=%d/a=%d ld=%d/%d/cb%u/r%u da=%#x/r3=%#llx ver=%d/%#x ur=%d al=%d/%d/%d/os=%d fa=%d/%#x fg=%#x/%u/%#llx k1=%#x/cb%u st=%llu/%llu/%llu/%llu",
	    qtee8_probe_level, qtee8_gf_lmask,
	    qtee8_km_e, qtee8_km_res, qtee8_km_send_err,
	    qtee8_lk_e, qtee8_lk_res, qtee8_gf_lk_post, qtee8_gf_lk_after,
	    qtee8_gf_load_e, qtee8_gf_load_res, qtee8_gf_load_cb, qtee8_gf_lreg,
	    qtee8_gf_dir_err, (unsigned long long)qtee8_gf_r3,
	    qtee8_gf_ver_res, qtee8_gf_ver_err,
	    qtee8_gf_ures,
	    qtee8_al_open, qtee8_al_load, qtee8_al_get, qtee8_al_os,
	    qtee8_fa_ld, qtee8_fa_se,
	    qtee8_fg_se, qtee8_fg_found, (unsigned long long)qtee8_fg_id,
	    qtee8_k1_err, qtee8_k1_cb,
	    (unsigned long long)qtee8_stats.time_ops,
	    (unsigned long long)qtee8_stats.rpmb_blocked,
	    (unsigned long long)qtee8_stats.fs_blocked,
	    (unsigned long long)qtee8_stats.gpfs_blocked);
	static char qtee8_gfus_detail[320];
	snprintf(qtee8_gfus_detail, sizeof(qtee8_gfus_detail),
	    "kmr=%d f=%d g=%d ret=%d/%d cb=%u/%u/%u db=%#x alt=%d/%#x pa=%u po=%#x/%#x/%#x fr=%#x/%#x fal=%d/%d ucb=%#x/%u lcb=%#x/%u/%d ldm=%#x/%#x l1=%d/%d/%d",
	    qtee8_km_ret_res, qtee8_fpapp_res, qtee8_gf_lk2_res, qtee8_gf_ret_e, qtee8_gf_ret_res,
	    qtee8_gf_dir_cb, qtee8_gf_dirb_cb, qtee8_gf_ver_cb, qtee8_gf_dirb_err,
	    qtee8_gf_alt_ld, qtee8_gf_alt_se, qtee8_gf_lk_arch, qtee8_po_se1, qtee8_po_se0, qtee8_po_mod,
	    qtee8_fa_r0, qtee8_fa_r1, qtee8_fal_load, qtee8_fal_get,
	    qtee8_ucb_h, qtee8_ucb_op, qtee8_last_cb_h, qtee8_last_cb_op, qtee8_last_cb_res,
	    qtee8_gf_ld_mask, qtee8_gf_sk_mask, qtee8_l1_open, qtee8_l1_get, qtee8_l1_buf);
	snprintf(qtee8_gfus_stages, sizeof(qtee8_gfus_stages),
	    "ver=%d/%#x bi2=%d/%#x sdi=%d/%#x det=%d/%#x/w28=%#x usi=%d/%#x/w28=%#x/w90=%#x detp=%d/%#x/w28=%#x spi=%d/%#x/val=%#x tap=%d/%#x",
	    qtee8_gf_ver_res, qtee8_gf_ver_err,
	    qtee8_gf_bi2_r, qtee8_gf_bi2_e,
	    qtee8_gf_sdi_r, qtee8_gf_sdi_e,
	    qtee8_gf_det_r, qtee8_gf_det_e, qtee8_gf_det_w28,
	    qtee8_gf_usi_r, qtee8_gf_usi_e, qtee8_gf_usi_w28, qtee8_gf_usi_w90,
	    qtee8_gf_detp_r, qtee8_gf_detp_e, qtee8_gf_detp_w28,
	    qtee8_gf_spi_res, qtee8_gf_spi_err, qtee8_gf_spi_val,
	    qtee8_gf_start_res, qtee8_gf_start_err);
	snprintf(qtee8_gfus_stage_cb, sizeof(qtee8_gfus_stage_cb),
	    "sdi=cb%u/ee%u/r3=%#x/fs%u/gp%u det=cb%u usi=cb%u/ee%u/r3=%#x/fs%u/gp%u detp=cb%u spi=cb%u/ee%u/r3=%#x/fs%u/gp%u tap=cb%u vdd=%d/%d",
	    qtee8_gf_sdi_cb, qtee8_gf_sdi_ee, qtee8_gf_sdi_r3, qtee8_gf_sdi_fsd, qtee8_gf_sdi_gpd,
	    qtee8_gf_det_cb,
	    qtee8_gf_usi_cb, qtee8_gf_usi_ee, qtee8_gf_usi_r3, qtee8_gf_usi_fsd, qtee8_gf_usi_gpd,
	    qtee8_gf_detp_cb,
	    qtee8_gf_spi_cb, qtee8_gf_spi_ee, qtee8_gf_spi_r3, qtee8_gf_spi_fsd, qtee8_gf_spi_gpd,
	    qtee8_gf_start_cb, qtee8_fp_vdd33_opt, qtee8_fp_vdd18_opt);
	lck_mtx_unlock(&qtee8_lock);
	/* Repeat short summary + detail + stages + stage_cb twice (30 s apart) so early logs survive without filling 16 KB kern.hakios.gfus_log. */
	for (unsigned i = 0; i < 2u; i++) {
		hakios_say("qtee8: gfus_summary[%u]: %s\n", i, qtee8_gfus_summary);
		hakios_say("qtee8: gfus_detail[%u]: %s\n", i, qtee8_gfus_detail);
		hakios_say("qtee8: gfus_stages[%u]: %s\n", i, qtee8_gfus_stages);
		hakios_say("qtee8: gfus_stage_cb[%u]: %s\n", i, qtee8_gfus_stage_cb);
		IOSleep(30000);
	}
	thread_terminate(current_thread());
}

void
hakios_qtee_sm8850_init(void)
{
	uint32_t level = 0;
	if (!PE_parse_boot_argn("gfus_probe", &level, sizeof(level)) || level == 0) {
		return;
	}
	if (level > 3u) {
		level = 3u;
	}
	qtee8_probe_level = (int)level;
	uint32_t vdd18 = 0, vdd33 = 0;
	if (PE_parse_boot_argn("gfus_vdd18", &vdd18, sizeof(vdd18)) && vdd18 != 0) {
		qtee8_fp_vdd18_opt = 1;
	}
	if (PE_parse_boot_argn("gfus_vdd33", &vdd33, sizeof(vdd33)) && vdd33 != 0) {
		qtee8_fp_vdd33_opt = 1;
	}
	hakios_say("qtee8: opt-in read-only gfus_probe=%u vdd18=%d vdd33=%d (RPMB/persist writes hard-blocked)\n",
	    level, qtee8_fp_vdd18_opt, qtee8_fp_vdd33_opt);

	thread_t th = THREAD_NULL;
	if (kernel_thread_start(qtee8_probe_thread, NULL, &th) == KERN_SUCCESS && th != THREAD_NULL) {
		thread_set_thread_name(th, "hakios-qtee8-probe");
		thread_deallocate(th);
	}
}
