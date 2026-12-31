/* SPDX-License-Identifier: MIT */
/*
 * iris_sm8850.c -- SM8850 (popsicle / canoe / kaanapali) Iris4 / VPU4.0 Phase 1
 * read-only hardware & TrustZone PAS bring-up probe.
 *
 * Opt-in via boot-arg:
 *   iris_probe=0 (default): returns immediately, zero MMIO, zero SMCs.
 *   iris_probe=1:           read-only probe after ADSP/MPSS bring-up:
 *                           1) queries TrustZone SCM_PAS_IS_SUPPORTED for video PAS IDs
 *                              (standard Venus/Iris PAS ID 9 plus SM8850 candidates),
 *                           2) reads apps-smmu@15000000 GR0 SMR/S2CR tables for non-secure
 *                              Iris4 stream IDs (0x1940, 0x1a20, 0x1944, 0x1943) & free slots,
 *                           3) checks for vpu40_2v_v1.mbn / vpu40_2v.mbn under /fw/.
 *
 * Safety boundaries:
 *   - NEVER touches secure context banks (0x1941, 0x1a21, 0x1945, 0x1946; vmid 9/10/11).
 *   - NEVER writes any SMMU, GCC, VIDEO_CC, or VIDC registers in Phase 1.
 *   - NEVER reads unclocked VIDC/VIDEO_CC registers before clocks/GDSCs are verified.
 */
#include <kern/clock.h>
#include <kern/thread.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <pexpert/pexpert.h>
#include <sys/sysctl.h>
#include <sys/systm.h>
#include <sys/vnode.h>
#include <sys/vnode_internal.h>

#include "board.h"
#include "iris_sm8850_hw.h"
#include "kernel.h"
#include "log.h"
#include "scm.h"
#include "smmu.h"

extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);
extern const uint8_t *hakios_image_file(const char *dir, const char *name,
    uint64_t *size, int *disk_out);

static uint32_t iris8_probe_level;
static char iris8_summary[384] = "off";

SYSCTL_DECL(_kern_hakios);
SYSCTL_STRING(_kern_hakios, OID_AUTO, iris_summary, CTLFLAG_RD | CTLFLAG_LOCKED,
    iris8_summary, sizeof(iris8_summary), "SM8850 Iris4/VPU4.0 Phase 1 probe summary");

static inline uint32_t
iris8_rd32(vm_offset_t addr)
{
	uint32_t v = *(const volatile uint32_t *)addr;
	__asm__ volatile ("dsb ld" ::: "memory");
	return v;
}

static bool
iris8_is_ns_sid(uint16_t sid)
{
	return sid == IRIS8_SID_NS_0 || sid == IRIS8_SID_NS_1 ||
	       sid == IRIS8_SID_NS_2 || sid == IRIS8_SID_NS_PIXEL;
}

static bool
iris8_fw_present(const char *name)
{
	uint64_t sz = 0;
	if (hakios_image_file("fw", name, &sz, NULL) != NULL && sz > 0) {
		return true;
	}
	char path[96];
	snprintf(path, sizeof(path), "/fw/%s", name);
	vnode_t vp = NULLVP;
	if (rootvnode != NULLVP &&
	    vnode_lookup(path, 0, &vp, vfs_context_kernel()) == 0) {
		vnode_put(vp);
		return true;
	}
	return false;
}

static void
iris8_probe_thread(void *arg __unused, wait_result_t wr __unused)
{
	/* Wait past early ADSP/MPSS/QTEE bring-up so we never contend on SCM or SMMU. */
	IOSleep(18000);

	/* 1. Read-only TrustZone SCM_PAS_IS_SUPPORTED check for Qualcomm video PAS IDs.
	 * Try fast 64-bit SiP SMC first, then fall back to standard/preemptible 64-bit SiP SMC
	 * (matching drivers/board/adreno.c:1507; some TZ builds reject SCM_FAST for PAS queries). */
	static const uint32_t pas_candidates[] = { 9u, 29u, 30u, 31u, 32u, 33u, 34u, 35u, 36u };
	const uint64_t how_fast = SCM_FAST | SCM_64 | SCM_SIP;
	const uint64_t how_slow = SCM_64 | SCM_SIP;
	uint32_t pas_ok_mask = 0u;
	uint32_t pas_slow_mask = 0u;
	int pas9_st = -999;
	uint64_t pas9_ans = 0;
	const char *pas9_path = "none";

	for (unsigned i = 0; i < sizeof(pas_candidates) / sizeof(pas_candidates[0]); i++) {
		uint32_t pid = pas_candidates[i];
		uint64_t ans = 0;
		const char *path = "fast";
		int st = hakios_scm_call(how_fast | SCM_PAS_IS_SUPPORTED, SCM_ONE_VALUE, pid, 0, 0, &ans);
		if (st != 0) {
			uint64_t slow_ans = 0;
			int slow_st = hakios_scm_call(how_slow | SCM_PAS_IS_SUPPORTED, SCM_ONE_VALUE, pid, 0, 0, &slow_ans);
			if (slow_st == 0 || st == -1) {
				st = slow_st;
				ans = slow_ans;
				path = "slow";
			}
		}
		if (pid == 9u) {
			pas9_st = st;
			pas9_ans = ans;
			pas9_path = path;
		}
		if (st == 0 && ans != 0) {
			pas_ok_mask |= (1u << i);
			if (path[0] == 's') {
				pas_slow_mask |= (1u << i);
			}
		}
		hakios_say("iris8: pas_is_supported(id=%u %s) st=%d ans=%llu\n",
		    pid, path, st, (unsigned long long)ans);
	}

	/* 2. Read-only apps-smmu@15000000 GR0 SMR/S2CR inspection (same 8 KB page range as mpss.c). */
	uint32_t smr_total = 0, cb_total = 0, smr_free = 0, ns_hits = 0;
	uint32_t ns_match_sids[4] = { 0, 0, 0, 0 };
	uint32_t ns_match_cbs[4] = { 0, 0, 0, 0 };
	vm_offset_t smmu = ml_io_map(IRIS8_APPS_SMMU_BASE, 0x2000);
	if (smmu != 0) {
		uint32_t idr0 = iris8_rd32(smmu + SMMU_IDR0);
		uint32_t idr1 = iris8_rd32(smmu + SMMU_IDR1);
		smr_total = idr0 & 0xffu;
		cb_total = idr1 & 0xffu;
		if (smr_total > 128u) {
			smr_total = 128u;
		}
		for (uint32_t n = 0; n < smr_total && SMMU_SMR(n) < 0xc00u; n++) {
			uint32_t smr = iris8_rd32(smmu + SMMU_SMR(n));
			if ((smr & (1u << 31)) == 0) {
				smr_free++;
				continue;
			}
			uint16_t sid = (uint16_t)(smr & 0x7fffu);
			uint32_t s2cr = iris8_rd32(smmu + SMMU_S2CR(n));
			if (iris8_is_ns_sid(sid)) {
				if (ns_hits < 4u) {
					ns_match_sids[ns_hits] = sid;
					ns_match_cbs[ns_hits] = s2cr;
				}
				ns_hits++;
				hakios_say("iris8: smmu SMR[%u]=%#x (sid=%#x) S2CR=%#x (type=%u cb=%u)\n",
				    n, smr, sid, s2cr, (s2cr >> 16) & 3u, s2cr & 0xffu);
			}
		}
	}

	/* 3. Check firmware presence in /fw/ (Phase 1 read-only). */
	bool fw_v1 = iris8_fw_present(IRIS8_FW_NAME_DEFAULT);
	bool fw_base = iris8_fw_present(IRIS8_FW_NAME_ALT);

	snprintf(iris8_summary, sizeof(iris8_summary),
	    "lvl=%u pas9=%d/%llu(%s) mask=%#x(s=%#x) smmu=%u/%u free=%u nshits=%u (%#x:%#x,%#x:%#x) fw=%d/%d carv=%#llx/%#llx",
	    iris8_probe_level, pas9_st, (unsigned long long)pas9_ans, pas9_path, pas_ok_mask, pas_slow_mask,
	    smr_total, cb_total, smr_free, ns_hits,
	    ns_match_sids[0], ns_match_cbs[0], ns_match_sids[1], ns_match_cbs[1],
	    fw_v1 ? 1 : 0, fw_base ? 1 : 0,
	    (unsigned long long)IRIS8_FW_MEM_BASE, (unsigned long long)IRIS8_FW_MEM_SIZE);

	/* Repeat every 30 s so the Phase 1 probe summary survives the 3 MB console ring. */
	for (unsigned i = 0; i < 16u; i++) {
		hakios_say("iris8: summary[%u]: %s\n", i, iris8_summary);
		IOSleep(30000);
	}
	thread_terminate(current_thread());
}

void
hakios_iris_sm8850_init(void)
{
	uint32_t level = 0;

	if (!PE_parse_boot_argn("iris_probe", &level, sizeof(level)) || level == 0) {
		return;
	}
	iris8_probe_level = level;
	snprintf(iris8_summary, sizeof(iris8_summary), "pending(lvl=%u)", level);
	hakios_say("iris8: opt-in read-only iris_probe=%u (SM8850 VPU4.0 Phase 1: PAS + SMMU NS + FW check)\n",
	    level);

	thread_t th = THREAD_NULL;
	if (kernel_thread_start(iris8_probe_thread, NULL, &th) == KERN_SUCCESS) {
		thread_set_thread_name(th, "hakios-iris8-probe");
		thread_deallocate(th);
	}
}
