/* SPDX-License-Identifier: MPL-2.0 */
/*
 * ffedge.c -- In-kernel bottom-corner / bottom-edge freeform gesture engine.
 *
 * Exposes /dev/hakios-ffedge and intercepts bottom-corner touches inside
 * drivers/board/input.c BEFORE redwood_edgeback_filter() and backboardd,
 * solving SpringBoard's bottom-edge Home-gesture cancellation/dead zone while
 * preserving normal taps, Home Bar center swipes, TabBar clicks, and EdgeBack.
 *
 * Safety:
 *   - Pure integer math (zero FP / NEON / ___udivti3).
 *   - Zero heap allocations, zero idle timers (one-shot pending timeout only).
 *   - Fail-open whenever disabled, locked, landscape, CC open, or UI detached.
 *   - Strict lock order: ffe_lock -> touch_lock (leaf).
 */
#include <kern/clock.h>
#include <kern/locks.h>
#include <kern/sched_prim.h>
#include <kern/thread_call.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <miscfs/devfs/devfs.h>
#include <sys/conf.h>
#include <sys/errno.h>
#include <sys/fcntl.h>
#include <sys/kauth.h>
#include <sys/proc.h>
#include <sys/board/ffedge.h>
#include <sys/board/input.h>
#include <sys/systm.h>
#include <sys/uio.h>

#define FFE_RING_CAP        64u
#define FFE_PENDING_CAP     32u

enum ffe_state {
	FFE_IDLE = 0,
	FFE_PENDING = 1,
	FFE_ACTIVE = 2,
	FFE_PASSTHROUGH = 3,
};

struct ffe_sample {
	uint64_t time_mach;
	uint32_t type;
	uint32_t finger;
	uint32_t x;
	uint32_t y;
};

static LCK_GRP_DECLARE(ffe_lck_grp, "hakios-ffedge");
static LCK_MTX_DECLARE(ffe_lock, &ffe_lck_grp);

static bool g_ffe_ready;
static bool g_ffe_ui_attached;
static struct hk_ffedge_config g_ffe_cfg;
static struct hk_ffedge_context g_ffe_ctx;
static struct hk_ffedge_stats g_ffe_stats;

static enum ffe_state g_ffe_state;
static uint32_t g_ffe_down_mask;
static uint32_t g_ffe_finger;
static uint8_t  g_ffe_right;
static int32_t  g_ffe_start_x10;
static int32_t  g_ffe_start_y10;
static uint32_t g_ffe_seq;
static uint32_t g_ffe_pending_gen;

/* r102: non-consuming bottom-center Home Bar swipe-up tracker (0 ms interrupt) */
static bool     g_ffe_hb_active;
static bool     g_ffe_hb_fired;
static uint32_t g_ffe_hb_finger;
static int32_t  g_ffe_hb_start_x10;
static int32_t  g_ffe_hb_start_y10;

static struct ffe_sample g_ffe_pending[FFE_PENDING_CAP];
static uint32_t g_ffe_pending_len;

static struct hk_ffedge_event g_ffe_ring[FFE_RING_CAP];
static uint32_t g_ffe_head;
static uint32_t g_ffe_tail;

static thread_call_t g_ffe_pending_call;

static uint32_t
ffe_clamp_u32(uint32_t v, uint32_t lo, uint32_t hi)
{
	return v < lo ? lo : (v > hi ? hi : v);
}

static uint64_t
ffe_now_ns(void)
{
	uint64_t ns = 0ULL;

	absolutetime_to_nanoseconds(mach_absolute_time(), &ns);
	return ns;
}

static bool
ffe_caller_is_springboard(void)
{
	char pname[32] = "";
	uid_t uid = kauth_cred_getuid(kauth_cred_get());

	if (uid != 0u && uid != 501u) {
		return false;
	}
	proc_selfname(pname, sizeof(pname));
	return strcmp(pname, "SpringBoard") == 0;
}

static bool
ffe_caller_allowed(void)
{
	if (suser(kauth_cred_get(), NULL) == 0) {
		return true;
	}
	return ffe_caller_is_springboard();
}

static void
ffe_default_config(struct hk_ffedge_config *c)
{
	static const uint32_t kDefaultLut[17] = {
		1000u, 960u, 900u, 830u, 755u, 675u, 595u, 515u,
		435u, 360u, 285u, 215u, 150u, 95u, 50u, 18u, 0u
	};
	uint32_t i;

	memset(c, 0, sizeof(*c));
	c->version = HK_FFE_ABI_VERSION;
	c->enabled = 0u;
	c->corner_mask = HK_FFE_CORNER_BOTH;
	c->screen_w_pt = 440u;
	c->screen_h_pt = 956u;
	c->rx_pt = 64u;
	c->ry_pt = 64u;
	c->pull_dist_pt = 16u;
	c->bottom_strip_pt = 12u;
	c->pending_timeout_ms = 180u;
	for (i = 0u; i < 17u; i++) {
		c->curve_lut[i] = kDefaultLut[i];
	}
}

static void
ffe_sanitize_config(struct hk_ffedge_config *c)
{
	uint32_t i, max_rx;

	c->version = HK_FFE_ABI_VERSION;
	c->enabled = c->enabled ? 1u : 0u;
	c->corner_mask &= HK_FFE_CORNER_BOTH;
	c->screen_w_pt = ffe_clamp_u32(c->screen_w_pt, 240u, 1200u);
	c->screen_h_pt = ffe_clamp_u32(c->screen_h_pt, 400u, 2400u);
	/* Always preserve >= 120 pt in the bottom center for Home Bar swipe-up */
	max_rx = (c->screen_w_pt > 140u) ? ((c->screen_w_pt - 120u) / 2u) : 80u;
	if (max_rx > 150u) max_rx = 150u;
	c->rx_pt = ffe_clamp_u32(c->rx_pt, 36u, max_rx);
	c->ry_pt = ffe_clamp_u32(c->ry_pt, 36u, 150u);
	c->pull_dist_pt = ffe_clamp_u32(c->pull_dist_pt, 8u, 36u);
	c->bottom_strip_pt = ffe_clamp_u32(c->bottom_strip_pt, 0u, 36u);
	c->pending_timeout_ms = ffe_clamp_u32(c->pending_timeout_ms, 80u, 260u);
	for (i = 0u; i < 17u; i++) {
		if (c->curve_lut[i] > 1000u) {
			c->curve_lut[i] = 1000u;
		}
	}
	c->reserved = 0u;
}

static void
ffe_ring_push_locked(uint8_t kind, uint8_t is_right, int32_t x10, int32_t y10, int32_t sx10, int32_t sy10)
{
	struct hk_ffedge_event ev;

	if (g_ffe_tail - g_ffe_head == FFE_RING_CAP) {
		g_ffe_head++;
		g_ffe_stats.events_dropped++;
	}
	memset(&ev, 0, sizeof(ev));
	ev.time_ns = ffe_now_ns();
	ev.seq = ++g_ffe_seq;
	ev.kind = kind;
	ev.is_right = is_right;
	ev.x_pt_x10 = (int16_t)(x10 < -30000 ? -30000 : (x10 > 30000 ? 30000 : x10));
	ev.y_pt_x10 = (int16_t)(y10 < -30000 ? -30000 : (y10 > 30000 ? 30000 : y10));
	ev.start_x_pt_x10 = (int16_t)(sx10 < -30000 ? -30000 : (sx10 > 30000 ? 30000 : sx10));
	ev.start_y_pt_x10 = (int16_t)(sy10 < -30000 ? -30000 : (sy10 > 30000 ? 30000 : sy10));
	g_ffe_ring[g_ffe_tail++ % FFE_RING_CAP] = ev;
}

static void
ffe_norm_to_pt_x10(uint32_t nx, uint32_t ny, int32_t *x10, int32_t *y10)
{
	uint32_t cx = nx > 65535u ? 65535u : nx;
	uint32_t cy = ny > 65535u ? 65535u : ny;

	*x10 = (int32_t)((cx * g_ffe_cfg.screen_w_pt * 10u + 32767u) / 65535u);
	*y10 = (int32_t)((cy * g_ffe_cfg.screen_h_pt * 10u + 32767u) / 65535u);
}

static bool
ffe_hit_corner_locked(int32_t x10, int32_t y10, uint8_t *right_out)
{
	int32_t w10 = (int32_t)(g_ffe_cfg.screen_w_pt * 10u);
	int32_t h10 = (int32_t)(g_ffe_cfg.screen_h_pt * 10u);
	int32_t rx10 = (int32_t)(g_ffe_cfg.rx_pt * 10u);
	int32_t ry10 = (int32_t)(g_ffe_cfg.ry_pt * 10u);
	int32_t strip10 = (int32_t)(g_ffe_cfg.bottom_strip_pt * 10u);
	int32_t dy10 = h10 - y10;
	int32_t dx10;
	uint8_t is_right;

	if (dy10 < 0 || dy10 > ry10 || rx10 <= 0 || ry10 <= 0) {
		return false;
	}
	if ((g_ffe_cfg.corner_mask & HK_FFE_CORNER_RIGHT) != 0u && (w10 - x10) >= 0 && (w10 - x10) <= rx10) {
		dx10 = w10 - x10;
		is_right = 1u;
	} else if ((g_ffe_cfg.corner_mask & HK_FFE_CORNER_LEFT) != 0u && x10 >= 0 && x10 <= rx10) {
		dx10 = x10;
		is_right = 0u;
	} else {
		return false;
	}

	/* Optional flat bottom-edge band within the corner's horizontal span */
	if (strip10 > 0 && dy10 <= strip10) {
		*right_out = is_right;
		return true;
	}

	/* Exact 17-entry LUT check matching the Settings WYSIWYG R-corner shape */
	{
		uint32_t scaled = ((uint32_t)dx10 * 16u * 256u) / (uint32_t)rx10;
		uint32_t idx = scaled >> 8;
		uint32_t frac = scaled & 255u;
		uint32_t pm0, pm1, pm;
		int32_t max_dy10;

		if (idx >= 16u) {
			pm = g_ffe_cfg.curve_lut[16];
		} else {
			pm0 = g_ffe_cfg.curve_lut[idx];
			pm1 = g_ffe_cfg.curve_lut[idx + 1u];
			pm = (pm0 * (256u - frac) + pm1 * frac) >> 8;
		}
		max_dy10 = (int32_t)(((uint64_t)ry10 * pm) / 1000ULL);
		if (dy10 <= max_dy10) {
			*right_out = is_right;
			return true;
		}
	}
	return false;
}

static void
ffe_flush_pending_locked(enum ffe_state next_state)
{
	uint32_t i;

	g_ffe_pending_gen++;
	if (g_ffe_pending_call != NULL) {
		(void)thread_call_cancel(g_ffe_pending_call);
	}
	for (i = 0u; i < g_ffe_pending_len; i++) {
		hakios_touch_inject_stamped(g_ffe_pending[i].type, g_ffe_pending[i].finger,
		    g_ffe_pending[i].x, g_ffe_pending[i].y, g_ffe_pending[i].time_mach);
	}
	g_ffe_pending_len = 0u;
	g_ffe_state = next_state;
}

static void
ffe_pending_timeout_cb(__unused thread_call_param_t p0, thread_call_param_t p1)
{
	uint32_t gen = (uint32_t)(uintptr_t)p1;

	lck_mtx_lock(&ffe_lock);
	if (g_ffe_state == FFE_PENDING && g_ffe_pending_gen == gen) {
		g_ffe_stats.flushed_timeout++;
		ffe_flush_pending_locked(g_ffe_down_mask == 0u ? FFE_IDLE : FFE_PASSTHROUGH);
	}
	lck_mtx_unlock(&ffe_lock);
}

static uint32_t
ffe_isqrt64(uint64_t v)
{
	uint64_t x = v, y;

	if (v == 0ULL) return 0u;
	y = (x + 1ULL) >> 1;
	while (y < x) {
		x = y;
		y = (x + v / x) >> 1;
	}
	return (uint32_t)x;
}

bool
hakios_ffedge_filter(uint32_t type, uint32_t finger, uint32_t x, uint32_t y,
    uint64_t time_mach, bool from_driver)
{
	uint32_t prev_mask, bit;
	bool consumed = false;
	bool wake_ui = false;

	if (!g_ffe_ready || type < HAKIOS_TOUCH_DOWN || type > HAKIOS_TOUCH_UP) {
		return false;
	}
	if (!from_driver || finger >= 16u) {
		return false;
	}

	bit = 1u << finger;
	lck_mtx_lock(&ffe_lock);

	prev_mask = g_ffe_down_mask;
	if (type == HAKIOS_TOUCH_UP) {
		g_ffe_down_mask &= ~bit;
	} else {
		g_ffe_down_mask |= bit;
	}

	/* Always pass through safely if disabled, detached, or blocked by system state */
	if (!g_ffe_cfg.enabled || !g_ffe_ui_attached || (g_ffe_ctx.flags & (HK_FFE_CTX_SCREEN_OFF |
	    HK_FFE_CTX_LOCKED | HK_FFE_CTX_CC_OPEN | HK_FFE_CTX_LANDSCAPE | HK_FFE_CTX_BLOCKED)) != 0u) {
		if (g_ffe_state == FFE_PENDING) {
			ffe_flush_pending_locked(g_ffe_down_mask == 0u ? FFE_IDLE : FFE_PASSTHROUGH);
		} else if (g_ffe_state == FFE_ACTIVE) {
			ffe_ring_push_locked(HK_FFE_EVT_CANCEL, g_ffe_right, g_ffe_start_x10, g_ffe_start_y10,
			    g_ffe_start_x10, g_ffe_start_y10);
			wake_ui = true;
			g_ffe_state = (g_ffe_down_mask == 0u) ? FFE_IDLE : FFE_PASSTHROUGH;
		} else if (g_ffe_down_mask == 0u) {
			g_ffe_state = FFE_IDLE;
		}
		lck_mtx_unlock(&ffe_lock);
		if (wake_ui) wakeup(&g_ffe_ring);
		return false;
	}

	/* r102: non-consuming 0 ms bottom-center Home Bar swipe-up detector.
	 * Never consumes touches so native iOS Home Bar / AppSwitcher runs untouched. */
	if (type == HAKIOS_TOUCH_DOWN && prev_mask == 0u) {
		int32_t hx10 = 0, hy10 = 0;
		ffe_norm_to_pt_x10(x, y, &hx10, &hy10);
		int32_t w10 = (int32_t)(g_ffe_cfg.screen_w_pt * 10u);
		int32_t h10 = (int32_t)(g_ffe_cfg.screen_h_pt * 10u);
		if (hy10 >= (h10 - 360) && hx10 >= 640 && hx10 <= (w10 - 640)) {
			g_ffe_hb_active = true;
			g_ffe_hb_fired = false;
			g_ffe_hb_finger = finger;
			g_ffe_hb_start_x10 = hx10;
			g_ffe_hb_start_y10 = hy10;
		} else {
			g_ffe_hb_active = false;
		}
	} else if (g_ffe_hb_active && finger == g_ffe_hb_finger) {
		if (type == HAKIOS_TOUCH_MOVE && !g_ffe_hb_fired) {
			int32_t hx10 = 0, hy10 = 0;
			ffe_norm_to_pt_x10(x, y, &hx10, &hy10);
			int32_t up10 = g_ffe_hb_start_y10 - hy10;
			int32_t dx10 = hx10 - g_ffe_hb_start_x10;
			if (dx10 < 0) dx10 = -dx10;
			if (up10 >= 100 && (up10 * 2) >= dx10) {
				g_ffe_hb_fired = true;
				ffe_ring_push_locked(HK_FFE_EVT_HOME_BAR_SWIPE, 0u, hx10, hy10,
				    g_ffe_hb_start_x10, g_ffe_hb_start_y10);
				wake_ui = true;
			}
		} else if (type == HAKIOS_TOUCH_UP) {
			g_ffe_hb_active = false;
			g_ffe_hb_fired = false;
		}
	}

	switch (g_ffe_state) {
	case FFE_IDLE: {
		int32_t x10 = 0, y10 = 0;
		uint8_t is_right = 0u;
		uint64_t deadline;

		if (type != HAKIOS_TOUCH_DOWN || prev_mask != 0u) {
			break;
		}
		ffe_norm_to_pt_x10(x, y, &x10, &y10);

		/* Record bottom-area DOWN coordinates for live Settings HUD (non-consuming) */
		if ((g_ffe_ctx.flags & HK_FFE_CTX_PREVIEW) != 0u &&
		    y10 >= (int32_t)((g_ffe_cfg.screen_h_pt > 240u ? (g_ffe_cfg.screen_h_pt - 240u) : 0u) * 10u)) {
			g_ffe_stats.last_down_x_pt = (uint32_t)(x10 / 10);
			g_ffe_stats.last_down_y_pt = (uint32_t)(y10 / 10);
			g_ffe_stats.last_down_seq++;
			ffe_ring_push_locked(HK_FFE_EVT_PEEK_DOWN,
			    (x10 >= (int32_t)(g_ffe_cfg.screen_w_pt * 5u)) ? 1u : 0u,
			    x10, y10, x10, y10);
			wake_ui = true;
		}

		if (!ffe_hit_corner_locked(x10, y10, &is_right)) {
			g_ffe_state = FFE_PASSTHROUGH;
			break;
		}
		g_ffe_stats.candidates++;
		g_ffe_state = FFE_PENDING;
		g_ffe_finger = finger;
		g_ffe_right = is_right;
		g_ffe_start_x10 = x10;
		g_ffe_start_y10 = y10;
		g_ffe_pending[0].time_mach = time_mach;
		g_ffe_pending[0].type = type;
		g_ffe_pending[0].finger = finger;
		g_ffe_pending[0].x = x;
		g_ffe_pending[0].y = y;
		g_ffe_pending_len = 1u;
		g_ffe_pending_gen++;
		if (g_ffe_pending_call != NULL) {
			clock_interval_to_deadline(g_ffe_cfg.pending_timeout_ms, NSEC_PER_MSEC, &deadline);
			(void)thread_call_enter1_delayed(g_ffe_pending_call,
			    (thread_call_param_t)(uintptr_t)g_ffe_pending_gen, deadline);
		}
		consumed = true;
		break;
	}

	case FFE_PENDING: {
		int32_t x10 = 0, y10 = 0, inward10, upward10;
		uint32_t dist10, thresh10;

		if (finger != g_ffe_finger) {
			if (type == HAKIOS_TOUCH_DOWN) {
				g_ffe_stats.flushed_multi++;
				ffe_flush_pending_locked(FFE_PASSTHROUGH);
			}
			break;
		}
		if (type == HAKIOS_TOUCH_DOWN) {
			ffe_flush_pending_locked(FFE_PASSTHROUGH);
			break;
		}
		if (type == HAKIOS_TOUCH_UP) {
			if (g_ffe_pending_len < FFE_PENDING_CAP) {
				g_ffe_pending[g_ffe_pending_len++] = (struct ffe_sample){ time_mach, type, finger, x, y };
			}
			g_ffe_stats.flushed_tap++;
			ffe_flush_pending_locked(g_ffe_down_mask == 0u ? FFE_IDLE : FFE_PASSTHROUGH);
			consumed = true;
			break;
		}
		/* MOVE */
		ffe_norm_to_pt_x10(x, y, &x10, &y10);
		inward10 = g_ffe_right ? (g_ffe_start_x10 - x10) : (x10 - g_ffe_start_x10);
		upward10 = g_ffe_start_y10 - y10;
		dist10 = ffe_isqrt64((uint64_t)((int64_t)inward10 * inward10 + (int64_t)upward10 * upward10));
		thresh10 = ffe_clamp_u32(g_ffe_cfg.pull_dist_pt * 10u, 80u, 360u);

		/* Reject clearly downward / outward movement immediately */
		if (upward10 < -80 || inward10 < -80) {
			g_ffe_stats.flushed_dir++;
			ffe_flush_pending_locked(FFE_PASSTHROUGH);
			break;
		}
		if (dist10 >= thresh10) {
			/* Accept 15..84 deg from horizontal (pure integer tan bounds):
			 * tan(15 deg) ~= 268/1000, tan(84 deg) ~= 9514/1000 (cot ~= 105/1000). */
			bool angle_ok = (inward10 > 0 && upward10 > 0 &&
			    (int64_t)upward10 * 1000LL >= (int64_t)inward10 * 268LL &&
			    (int64_t)inward10 * 1000LL >= (int64_t)upward10 * 105LL);
			/* Flat bottom-edge slide (near literal edge y >= H-24pt): allow slightly steeper up-inward */
			if (!angle_ok && g_ffe_start_y10 >= (int32_t)((g_ffe_cfg.screen_h_pt - 24u) * 10u) &&
			    upward10 > 60 && inward10 >= 0) {
				angle_ok = true;
			}
			if (angle_ok) {
				g_ffe_pending_gen++;
				if (g_ffe_pending_call != NULL) {
					(void)thread_call_cancel(g_ffe_pending_call);
				}
				g_ffe_pending_len = 0u;
				g_ffe_state = FFE_ACTIVE;
				g_ffe_stats.claimed++;
				ffe_ring_push_locked(HK_FFE_EVT_BEGIN, g_ffe_right, g_ffe_start_x10, g_ffe_start_y10,
				    g_ffe_start_x10, g_ffe_start_y10);
				ffe_ring_push_locked(HK_FFE_EVT_MOVE, g_ffe_right, x10, y10,
				    g_ffe_start_x10, g_ffe_start_y10);
				wake_ui = true;
				consumed = true;
			} else {
				g_ffe_stats.flushed_dir++;
				ffe_flush_pending_locked(FFE_PASSTHROUGH);
			}
			break;
		}
		if (g_ffe_pending_len < FFE_PENDING_CAP) {
			g_ffe_pending[g_ffe_pending_len++] = (struct ffe_sample){ time_mach, type, finger, x, y };
			consumed = true;
		} else {
			g_ffe_stats.flushed_timeout++;
			ffe_flush_pending_locked(FFE_PASSTHROUGH);
		}
		break;
	}

	case FFE_ACTIVE: {
		int32_t x10 = 0, y10 = 0;

		if (finger != g_ffe_finger) {
			consumed = true;
			break;
		}
		ffe_norm_to_pt_x10(x, y, &x10, &y10);
		if (type == HAKIOS_TOUCH_MOVE) {
			ffe_ring_push_locked(HK_FFE_EVT_MOVE, g_ffe_right, x10, y10, g_ffe_start_x10, g_ffe_start_y10);
		} else {
			ffe_ring_push_locked(HK_FFE_EVT_END, g_ffe_right, x10, y10, g_ffe_start_x10, g_ffe_start_y10);
			g_ffe_state = (g_ffe_down_mask == 0u) ? FFE_IDLE : FFE_PASSTHROUGH;
		}
		wake_ui = true;
		consumed = true;
		break;
	}

	case FFE_PASSTHROUGH:
	default:
		if (g_ffe_down_mask == 0u) {
			g_ffe_state = FFE_IDLE;
		}
		break;
	}

	lck_mtx_unlock(&ffe_lock);
	if (wake_ui) {
		wakeup(&g_ffe_ring);
	}
	return consumed;
}

static int
ffe_open(__unused dev_t dev, int flags, __unused int devtype, __unused struct proc *p)
{
	if (!ffe_caller_allowed()) {
		return EPERM;
	}
	if ((flags & FREAD) != 0 && ffe_caller_is_springboard()) {
		lck_mtx_lock(&ffe_lock);
		g_ffe_head = g_ffe_tail;
		g_ffe_ui_attached = true;
		lck_mtx_unlock(&ffe_lock);
	}
	return 0;
}

static int
ffe_close(__unused dev_t dev, __unused int flags, __unused int devtype, __unused struct proc *p)
{
	if (ffe_caller_is_springboard()) {
		lck_mtx_lock(&ffe_lock);
		g_ffe_ui_attached = false;
		if (g_ffe_state == FFE_PENDING) {
			ffe_flush_pending_locked(g_ffe_down_mask == 0u ? FFE_IDLE : FFE_PASSTHROUGH);
		} else if (g_ffe_state == FFE_ACTIVE) {
			g_ffe_state = (g_ffe_down_mask == 0u) ? FFE_IDLE : FFE_PASSTHROUGH;
		}
		lck_mtx_unlock(&ffe_lock);
	}
	return 0;
}

static int
ffe_read(__unused dev_t dev, struct uio *uio, __unused int ioflag)
{
	struct hk_ffedge_event ev;
	int error = 0, moved = 0;

	if (!ffe_caller_allowed()) {
		return EPERM;
	}
	if (uio_resid(uio) < (user_ssize_t)sizeof(ev)) {
		return EINVAL;
	}
	lck_mtx_lock(&ffe_lock);
	while (g_ffe_head == g_ffe_tail) {
		error = msleep(&g_ffe_ring, &ffe_lock, PZERO | PCATCH, "hk-ffedge", NULL);
		if (error) {
			lck_mtx_unlock(&ffe_lock);
			return error;
		}
	}
	while (g_ffe_head != g_ffe_tail && uio_resid(uio) >= (user_ssize_t)sizeof(ev)) {
		ev = g_ffe_ring[g_ffe_head++ % FFE_RING_CAP];
		lck_mtx_unlock(&ffe_lock);
		error = uiomove((caddr_t)&ev, sizeof(ev), uio);
		lck_mtx_lock(&ffe_lock);
		if (error) {
			break;
		}
		moved++;
	}
	lck_mtx_unlock(&ffe_lock);
	return moved ? 0 : error;
}

static int
ffe_ioctl(__unused dev_t dev, u_long cmd, caddr_t data, __unused int fflag, __unused struct proc *p)
{
	if (!ffe_caller_allowed()) {
		return EPERM;
	}
	switch (cmd) {
	case HK_FFE_IOC_SET_CONFIG: {
		struct hk_ffedge_config cfg;
		memcpy(&cfg, data, sizeof(cfg));
		ffe_sanitize_config(&cfg);
		lck_mtx_lock(&ffe_lock);
		g_ffe_cfg = cfg;
		if (!cfg.enabled && g_ffe_state == FFE_PENDING) {
			ffe_flush_pending_locked(g_ffe_down_mask == 0u ? FFE_IDLE : FFE_PASSTHROUGH);
		}
		lck_mtx_unlock(&ffe_lock);
		return 0;
	}
	case HK_FFE_IOC_GET_CONFIG:
		lck_mtx_lock(&ffe_lock);
		memcpy(data, &g_ffe_cfg, sizeof(g_ffe_cfg));
		lck_mtx_unlock(&ffe_lock);
		return 0;
	case HK_FFE_IOC_SET_CONTEXT: {
		struct hk_ffedge_context ctx;
		memcpy(&ctx, data, sizeof(ctx));
		ctx.version = HK_FFE_ABI_VERSION;
		ctx.flags &= (HK_FFE_CTX_SCREEN_OFF | HK_FFE_CTX_LOCKED |
		    HK_FFE_CTX_CC_OPEN | HK_FFE_CTX_LANDSCAPE | HK_FFE_CTX_BLOCKED | HK_FFE_CTX_PREVIEW);
		ctx.reserved[0] = ctx.reserved[1] = 0u;
		lck_mtx_lock(&ffe_lock);
		g_ffe_ctx = ctx;
		lck_mtx_unlock(&ffe_lock);
		return 0;
	}
	case HK_FFE_IOC_GET_STATS: {
		struct hk_ffedge_stats st;
		lck_mtx_lock(&ffe_lock);
		st = g_ffe_stats;
		st.enabled = g_ffe_cfg.enabled;
		st.ui_attached = g_ffe_ui_attached ? 1u : 0u;
		st.context_flags = g_ffe_ctx.flags;
		lck_mtx_unlock(&ffe_lock);
		memcpy(data, &st, sizeof(st));
		return 0;
	}
	default:
		return ENOTTY;
	}
}

static const struct cdevsw ffe_cdevsw = {
	.d_open = ffe_open, .d_close = ffe_close, .d_read = ffe_read, .d_write = eno_rdwrt,
	.d_ioctl = ffe_ioctl, .d_stop = eno_stop, .d_reset = eno_reset, .d_select = eno_select,
	.d_mmap = eno_mmap, .d_strategy = eno_strat, .d_type = 0
};

void
hakios_ffedge_init(void)
{
	int major;

	ffe_default_config(&g_ffe_cfg);
	g_ffe_ctx.version = HK_FFE_ABI_VERSION;
	g_ffe_pending_call = thread_call_allocate(ffe_pending_timeout_cb, NULL);
	major = cdevsw_add(-1, &ffe_cdevsw);
	if (major < 0 || devfs_make_node(makedev(major, 0), DEVFS_CHAR, UID_ROOT, GID_WHEEL, 0666,
	    "hakios-ffedge") == NULL) {
		printf("hakios-ffedge: cannot create /dev/hakios-ffedge\n");
		return;
	}
	g_ffe_ready = true;
	printf("hakios-ffedge: /dev/hakios-ffedge ready (fail-open until SpringBoard attaches)\n");
}
