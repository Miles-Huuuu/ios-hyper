/* SPDX-License-Identifier: MPL-2.0 */
/*
 * ffedge.h -- Kernel/userspace ABI for Hyper-IOS bottom-corner / bottom-edge
 * freeform gesture channel (/dev/hakios-ffedge).
 *
 * Pure integer POD structures; zero floating-point. Dual-compiled in XNU and
 * SpringBoard (libhakios-freeform.dylib).
 */
#ifndef _SYS_BOARD_FFEDGE_H_
#define _SYS_BOARD_FFEDGE_H_

#include <stdint.h>

#if defined(KERNEL)
#include <sys/ioccom.h>
#elif defined(__APPLE__) || defined(__linux__)
#include <sys/ioctl.h>
#endif

#define HK_FFE_DEVICE               "/dev/hakios-ffedge"
#define HK_FFE_ABI_VERSION          1u

/* Active corner mask */
#define HK_FFE_CORNER_LEFT          (1u << 0)
#define HK_FFE_CORNER_RIGHT         (1u << 1)
#define HK_FFE_CORNER_BOTH          (HK_FFE_CORNER_LEFT | HK_FFE_CORNER_RIGHT)

/* Context block flags */
#define HK_FFE_CTX_SCREEN_OFF       (1u << 0)
#define HK_FFE_CTX_LOCKED           (1u << 1)
#define HK_FFE_CTX_CC_OPEN          (1u << 2)
#define HK_FFE_CTX_LANDSCAPE        (1u << 3)
#define HK_FFE_CTX_BLOCKED          (1u << 4)
#define HK_FFE_CTX_PREVIEW          (1u << 5)  /* Settings tuner active: emit PEEK_DOWN coords */

/* Kernel -> SpringBoard event kinds */
#define HK_FFE_EVT_BEGIN            1u
#define HK_FFE_EVT_MOVE             2u
#define HK_FFE_EVT_END              3u
#define HK_FFE_EVT_CANCEL           4u
#define HK_FFE_EVT_PEEK_DOWN        5u  /* non-consuming corner-area down for Settings coord HUD */
#define HK_FFE_EVT_HOME_BAR_SWIPE   6u  /* non-consuming bottom-center swipe-up (0 ms Home Bar interrupt) */

struct hk_ffedge_config {
	uint32_t version;               /* HK_FFE_ABI_VERSION */
	uint32_t enabled;               /* 0/1 */
	uint32_t corner_mask;           /* HK_FFE_CORNER_* */
	uint32_t screen_w_pt;           /* logical screen width in pt (e.g. 440) */
	uint32_t screen_h_pt;           /* logical screen height in pt (e.g. 956) */
	uint32_t rx_pt;                 /* corner width along bottom edge, 36..150 pt */
	uint32_t ry_pt;                 /* corner height along side edge, 36..150 pt */
	uint32_t pull_dist_pt;          /* swipe distance to claim gesture, 8..36 pt */
	uint32_t bottom_strip_pt;       /* optional extra flat bottom-edge band (0..36 pt) */
	uint32_t pending_timeout_ms;    /* 80..260 ms (default 180) */
	uint32_t curve_lut[17];         /* permille 0..1000 max dy/ry at dx/rx = i/16 */
	uint32_t reserved;
};

struct hk_ffedge_context {
	uint32_t version;               /* HK_FFE_ABI_VERSION */
	uint32_t flags;                 /* HK_FFE_CTX_* */
	uint32_t reserved[2];
};

struct hk_ffedge_event {
	uint64_t time_ns;
	uint32_t seq;
	uint8_t  kind;                  /* HK_FFE_EVT_* */
	uint8_t  is_right;              /* 0=left, 1=right */
	uint16_t reserved0;
	int16_t  x_pt_x10;              /* logical X in tenths of pt */
	int16_t  y_pt_x10;              /* logical Y in tenths of pt */
	int16_t  start_x_pt_x10;        /* initial down X in tenths of pt */
	int16_t  start_y_pt_x10;        /* initial down Y in tenths of pt */
	uint32_t reserved1;
};

struct hk_ffedge_stats {
	uint32_t enabled;
	uint32_t ui_attached;
	uint32_t context_flags;
	uint32_t candidates;
	uint32_t claimed;
	uint32_t flushed_tap;
	uint32_t flushed_dir;
	uint32_t flushed_timeout;
	uint32_t flushed_multi;
	uint32_t events_dropped;
	uint32_t last_down_x_pt;
	uint32_t last_down_y_pt;
	uint32_t last_down_seq;
	uint32_t reserved;
};

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(struct hk_ffedge_config) == 112u, "hk_ffedge_config ABI must be 112 bytes");
_Static_assert(sizeof(struct hk_ffedge_context) == 16u, "hk_ffedge_context ABI must be 16 bytes");
_Static_assert(sizeof(struct hk_ffedge_event) == 32u, "hk_ffedge_event ABI must be 32 bytes");
_Static_assert(sizeof(struct hk_ffedge_stats) == 56u, "hk_ffedge_stats ABI must be 56 bytes");
#endif

#if defined(_IO) && defined(_IOR) && defined(_IOW)
#define HK_FFE_IOC_SET_CONFIG       _IOW('F', 1, struct hk_ffedge_config)
#define HK_FFE_IOC_GET_CONFIG       _IOR('F', 2, struct hk_ffedge_config)
#define HK_FFE_IOC_SET_CONTEXT      _IOW('F', 3, struct hk_ffedge_context)
#define HK_FFE_IOC_GET_STATS        _IOR('F', 4, struct hk_ffedge_stats)
#endif

#ifdef KERNEL
void hakios_ffedge_init(void);
bool hakios_ffedge_filter(uint32_t type, uint32_t finger, uint32_t x, uint32_t y,
    uint64_t time_mach, bool from_driver);
#endif

#endif /* _SYS_BOARD_FFEDGE_H_ */
