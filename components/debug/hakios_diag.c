/*
 * hakios_diag.c -- Setuid-root on-device diagnostic collector for Settings > Xiaomi.
 *
 * Collects without needing SSH/PC:
 *   - kern.bootargs
 *   - Fingerprint (gfus_summary / gfus / qtee_sm8850) from kernel dmesg
 *   - Infrared (/dev/hakios-ir read-only PROBE + GET_STATUS + hakios-ir dmesg)
 *   - 2FA (127.0.0.1:6969 /health + redwood_anisetted / akd processes)
 *   - AWDL & CarPlay (awdl0 interface flags/IP + wifip2pd / accessoryd / caraccessoryd / carkitd)
 *
 * Usage:
 *   hakios-diag [--section all|fp|ir|net] [--no-probe] [--to-console]
 *
 * Copyright (c) 2026 Hyper-IOS contributors. MIT License.
 */
#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/param.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "board/hakios_ir.h"

extern char **environ;

static bool
contains_ci(const char *hay, const char *needle)
{
	if (!hay || !needle || !*needle) {
		return false;
	}
	size_t nlen = strlen(needle);
	for (const char *p = hay; *p; p++) {
		size_t i = 0;
		while (i < nlen && p[i] &&
		       tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
			i++;
		}
		if (i == nlen) {
			return true;
		}
	}
	return false;
}

static bool
match_any_ci(const char *line, const char *const *pats, size_t n)
{
	for (size_t i = 0; i < n; i++) {
		if (contains_ci(line, pats[i])) {
			return true;
		}
	}
	return false;
}

/* Read kernel dmesg via /var/jb/sbin/dmesg (primary) or /sbin/dmesg. */
static char *
capture_dmesg(size_t *out_len)
{
	*out_len = 0;
	const char *dmesg_paths[] = { "/var/jb/sbin/dmesg", "/sbin/dmesg", "/usr/sbin/dmesg" };
	const char *bin = NULL;
	for (size_t i = 0; i < sizeof(dmesg_paths) / sizeof(dmesg_paths[0]); i++) {
		if (access(dmesg_paths[i], X_OK) == 0) {
			bin = dmesg_paths[i];
			break;
		}
	}
	if (!bin) {
		return NULL;
	}

	int pfd[2];
	if (pipe(pfd) != 0) {
		return NULL;
	}

	posix_spawn_file_actions_t fa;
	posix_spawn_file_actions_init(&fa);
	posix_spawn_file_actions_addclose(&fa, pfd[0]);
	posix_spawn_file_actions_adddup2(&fa, pfd[1], STDOUT_FILENO);
	posix_spawn_file_actions_adddup2(&fa, pfd[1], STDERR_FILENO);
	posix_spawn_file_actions_addclose(&fa, pfd[1]);

	char *argv[] = { (char *)bin, NULL };
	pid_t pid = 0;
	int rc = posix_spawn(&pid, bin, &fa, NULL, argv, environ);
	posix_spawn_file_actions_destroy(&fa);
	close(pfd[1]);
	if (rc != 0) {
		close(pfd[0]);
		return NULL;
	}

	size_t cap = 256 * 1024;
	size_t len = 0;
	const size_t max_cap = 2 * 1024 * 1024;
	char *buf = malloc(cap);
	if (!buf) {
		close(pfd[0]);
		(void)waitpid(pid, NULL, 0);
		return NULL;
	}

	struct pollfd pf = { .fd = pfd[0], .events = POLLIN };
	for (;;) {
		int pr = poll(&pf, 1, 2000);
		if (pr <= 0) {
			break;
		}
		if (len + 8192 > cap) {
			if (cap >= max_cap) {
				/* Keep reading to drain pipe, discard oldest tail */
				char sink[4096];
				ssize_t dr = read(pfd[0], sink, sizeof(sink));
				if (dr <= 0) {
					break;
				}
				continue;
			}
			size_t ncap = cap * 2;
			if (ncap > max_cap) {
				ncap = max_cap;
			}
			char *nb = realloc(buf, ncap);
			if (!nb) {
				break;
			}
			buf = nb;
			cap = ncap;
		}
		ssize_t r = read(pfd[0], buf + len, cap - len - 1);
		if (r <= 0) {
			break;
		}
		len += (size_t)r;
	}
	close(pfd[0]);
	int st = 0;
	(void)waitpid(pid, &st, 0);
	buf[len] = '\0';
	*out_len = len;
	return buf;
}

static void
print_matching_lines(FILE *out, const char *buf, const char *const *pats, size_t npats,
                     size_t max_lines, char *last_match, size_t last_cap)
{
	if (last_match && last_cap > 0) {
		last_match[0] = '\0';
	}
	if (!buf || !*buf) {
		fprintf(out, "  (dmesg unavailable or empty)\n");
		return;
	}

	/* First pass: collect line pointers matching pats */
	size_t cap = 64;
	size_t cnt = 0;
	const char **starts = malloc(cap * sizeof(char *));
	size_t *lens = malloc(cap * sizeof(size_t));
	if (!starts || !lens) {
		free(starts);
		free(lens);
		return;
	}

	const char *p = buf;
	while (*p) {
		const char *nl = strchr(p, '\n');
		size_t ll = nl ? (size_t)(nl - p) : strlen(p);
		if (ll > 0) {
			char tmp[1024];
			size_t cl = ll < sizeof(tmp) - 1 ? ll : sizeof(tmp) - 1;
			memcpy(tmp, p, cl);
			tmp[cl] = '\0';
			if (match_any_ci(tmp, pats, npats)) {
				if (cnt == cap) {
					cap *= 2;
					const char **ns = realloc(starts, cap * sizeof(char *));
					size_t *nlens = realloc(lens, cap * sizeof(size_t));
					if (!ns || !nlens) {
						free(ns ? ns : starts);
						free(nlens ? nlens : lens);
						return;
					}
					starts = ns;
					lens = nlens;
				}
				starts[cnt] = p;
				lens[cnt] = ll;
				cnt++;
				if (last_match && last_cap > 0) {
					size_t copy = ll < last_cap - 1 ? ll : last_cap - 1;
					memcpy(last_match, p, copy);
					last_match[copy] = '\0';
				}
			}
		}
		if (!nl) {
			break;
		}
		p = nl + 1;
	}

	if (cnt == 0) {
		fprintf(out, "  (no matching lines)\n");
	} else {
		size_t start = cnt > max_lines ? cnt - max_lines : 0;
		if (start > 0) {
			fprintf(out, "  ... (%zu earlier lines omitted, showing last %zu of %zu)\n",
			        start, cnt - start, cnt);
		}
		for (size_t i = start; i < cnt; i++) {
			fprintf(out, "  %.*s\n", (int)lens[i], starts[i]);
		}
	}

	free(starts);
	free(lens);
}

static char *
capture_boot_log_buf(size_t *out_len)
{
	if (out_len) {
		*out_len = 0;
	}
	size_t sz = 0;
	if (sysctlbyname("kern.hakios.boot_log", NULL, &sz, NULL, 0) != 0 || sz == 0) {
		return NULL;
	}
	size_t cap = sz + 65536u;
	if (cap > 2u * 1024u * 1024u) {
		cap = 2u * 1024u * 1024u;
	}
	char *buf = malloc(cap);
	if (!buf) {
		return NULL;
	}
	size_t got = cap - 1u;
	if (sysctlbyname("kern.hakios.boot_log", buf, &got, NULL, 0) != 0) {
		free(buf);
		return NULL;
	}
	/* Replace embedded NULs with spaces so string scanning never truncates early. */
	while (got > 0 && buf[got - 1u] == '\0') {
		got--;
	}
	for (size_t i = 0; i < got; i++) {
		if (buf[i] == '\0') {
			buf[i] = ' ';
		}
	}
	buf[got] = '\0';
	if (out_len) {
		*out_len = got;
	}
	return buf;
}

static void
print_filtered_lines(FILE *out, const char *buf, const char *src_name,
                     const char *const *pats, size_t npats,
                     const char *const *excls, size_t nexcls,
                     size_t max_lines)
{
	if (!buf || !*buf) {
		fprintf(out, "  (%s unavailable or empty)\n", src_name ? src_name : "log");
		return;
	}
	size_t cap = 128;
	size_t cnt = 0;
	const char **starts = malloc(cap * sizeof(char *));
	size_t *lens = malloc(cap * sizeof(size_t));
	if (!starts || !lens) {
		free(starts);
		free(lens);
		return;
	}
	const char *p = buf;
	while (*p) {
		const char *nl = strchr(p, '\n');
		size_t ll = nl ? (size_t)(nl - p) : strlen(p);
		if (ll > 0) {
			char tmp[1024];
			size_t cl = ll < sizeof(tmp) - 1 ? ll : sizeof(tmp) - 1;
			memcpy(tmp, p, cl);
			tmp[cl] = '\0';
			if (match_any_ci(tmp, pats, npats) &&
			    (nexcls == 0 || !match_any_ci(tmp, excls, nexcls))) {
				if (cnt == cap) {
					cap *= 2;
					const char **ns = realloc(starts, cap * sizeof(char *));
					size_t *nlens = realloc(lens, cap * sizeof(size_t));
					if (!ns || !nlens) {
						free(ns ? ns : starts);
						free(nlens ? nlens : lens);
						return;
					}
					starts = ns;
					lens = nlens;
				}
				starts[cnt] = p;
				lens[cnt] = ll;
				cnt++;
			}
		}
		if (!nl) {
			break;
		}
		p = nl + 1;
	}
	if (cnt == 0) {
		fprintf(out, "  (no matching lines in %s)\n", src_name ? src_name : "log");
	} else {
		size_t start = cnt > max_lines ? cnt - max_lines : 0;
		if (start > 0) {
			fprintf(out, "  ... (%zu earlier lines omitted, showing last %zu of %zu from %s)\n",
			        start, cnt - start, cnt, src_name ? src_name : "log");
		} else {
			fprintf(out, "  (%zu matching lines from %s)\n", cnt, src_name ? src_name : "log");
		}
		for (size_t i = start; i < cnt; i++) {
			fprintf(out, "  %.*s\n", (int)lens[i], starts[i]);
		}
	}
	free(starts);
	free(lens);
}

static void
check_iface_info(FILE *out, const char *ifname)
{
	struct ifaddrs *ifa = NULL;
	if (getifaddrs(&ifa) != 0 || !ifa) {
		fprintf(out, "  %s: getifaddrs failed\n", ifname);
		return;
	}
	bool seen = false;
	for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
		if (!p->ifa_name || strcmp(p->ifa_name, ifname) != 0) {
			continue;
		}
		if (!seen) {
			fprintf(out, "  %s: flags=%#x (%s%s)\n",
			        ifname, p->ifa_flags,
			        (p->ifa_flags & IFF_UP) ? "UP" : "DOWN",
			        (p->ifa_flags & IFF_RUNNING) ? ",RUNNING" : "");
			seen = true;
		}
		if (p->ifa_addr && p->ifa_addr->sa_family == AF_INET) {
			char ip[INET_ADDRSTRLEN];
			struct sockaddr_in *s4 = (struct sockaddr_in *)p->ifa_addr;
			if (inet_ntop(AF_INET, &s4->sin_addr, ip, sizeof(ip))) {
				fprintf(out, "    inet %s\n", ip);
			}
		} else if (p->ifa_addr && p->ifa_addr->sa_family == AF_INET6) {
			char ip[INET6_ADDRSTRLEN];
			struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)p->ifa_addr;
			if (inet_ntop(AF_INET6, &s6->sin6_addr, ip, sizeof(ip))) {
				fprintf(out, "    inet6 %s\n", ip);
			}
		}
	}
	if (!seen) {
		fprintf(out, "  %s: interface not present\n", ifname);
	}
	freeifaddrs(ifa);
}

static void
check_processes_list(FILE *out, const char *const *targets, size_t ntargets)
{
	int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
	size_t sz = 0;
	if (sysctl(mib, 4, NULL, &sz, NULL, 0) != 0 || sz == 0) {
		fprintf(out, "  processes: sysctl KERN_PROC_ALL failed\n");
		return;
	}
	sz += sz / 8 + 4096;
	struct kinfo_proc *procs = malloc(sz);
	if (!procs) {
		return;
	}
	if (sysctl(mib, 4, procs, &sz, NULL, 0) != 0) {
		free(procs);
		fprintf(out, "  processes: sysctl read failed\n");
		return;
	}
	size_t count = sz / sizeof(struct kinfo_proc);
	fprintf(out, "  daemons:\n");
	int found = 0;
	for (size_t i = 0; i < count; i++) {
		const char *comm = procs[i].kp_proc.p_comm;
		for (size_t t = 0; t < ntargets; t++) {
			if (strncmp(comm, targets[t], MAXCOMLEN) == 0) {
				fprintf(out, "    pid=%-6d %s\n", (int)procs[i].kp_proc.p_pid, comm);
				found++;
				break;
			}
		}
	}
	if (!found) {
		fprintf(out, "    (none of target daemons running)\n");
	}
	free(procs);
}

static void check_awdl_iface(FILE *out);
static void dump_full_telemetry_header(FILE *out);

static void
dump_wifi_section(FILE *out, const char *logbuf, const char *src_name)
{
	static const char *const wifi_procs[] = { "wifid", "wifip2pd", "configd", "locationd" };
	static const char *const wifi_pats[] = {
		"nw: pk:", "apple80211:", "wifi:", "wifid", "WiFiDeviceClient",
		"HakiosWLAN", "pcie: the radio", "en0 link"
	};
	static const char *const wifi_excls[] = {
		"WMI scan channel", "WMI channel ", "WMI real scan", "WMI 5GHz first",
		"RX returned", "RX to iOS", "RX group-key", "speed [", "speed2:",
		"RX drops", "RX last drop", "awdl_rx", "awdl_miss"
	};
	char sbuf[2048];
	size_t sz;
	int iv = -1;
	unsigned uv = 0;

	fprintf(out, "[Wi-Fi / Link-Loss / Auto-Join]\n");
	check_iface_info(out, "en0");
	check_processes_list(out, wifi_procs, sizeof(wifi_procs) / sizeof(wifi_procs[0]));

	memset(sbuf, 0, sizeof(sbuf));
	sz = sizeof(sbuf) - 1u;
	if (sysctlbyname("hw.hakios_wifi_country", sbuf, &sz, NULL, 0) == 0) {
		fprintf(out, "  wifi_country: %s", sbuf);
	}
	sz = sizeof(iv);
	if (sysctlbyname("hw.hakios_wifi_maxbw", &iv, &sz, NULL, 0) == 0) {
		fprintf(out, " | maxbw=%d", iv);
	}
	sz = sizeof(iv);
	if (sysctlbyname("hw.hakios_wifi_power_save", &iv, &sz, NULL, 0) == 0) {
		fprintf(out, " | ps=%d", iv);
	}
	sz = sizeof(uv);
	if (sysctlbyname("hw.hakios_wifi_keepalive_s", &uv, &sz, NULL, 0) == 0) {
		fprintf(out, " | keepalive=%us", uv);
	}
	fprintf(out, "\n");

	memset(sbuf, 0, sizeof(sbuf));
	sz = sizeof(sbuf) - 1u;
	if (sysctlbyname("kern.hakios.wifi_diag", sbuf, &sz, NULL, 0) == 0 && sbuf[0]) {
		fprintf(out, "-- kern.hakios.wifi_diag --\n%s", sbuf);
		if (sbuf[strlen(sbuf) - 1u] != '\n') {
			fputc('\n', out);
		}
	}
	fprintf(out, "-- Wi-Fi event timeline (filtered, scan-channel noise stripped) --\n");
	print_filtered_lines(out, logbuf, src_name,
	    wifi_pats, sizeof(wifi_pats) / sizeof(wifi_pats[0]),
	    wifi_excls, sizeof(wifi_excls) / sizeof(wifi_excls[0]), 400);
	fprintf(out, "\n");
}

static void
dump_bt_section(FILE *out, const char *logbuf, const char *src_name)
{
	static const char *const bt_procs[] = {
		"bluetoothd", "BTAvrcp", "audiomxd", "audioaccessoryd",
		"sharingd", "accessoryd", "mediaserverd", "coreaudiod"
	};
	static const char *const bt_pats[] = {
		"bt:", "bluetooth", "airpods", "audioaccessory", "avrcp",
		"a2dp", "hfp", "sco", "audiomxd", "sharingd", "accessoryd",
		"has no keys", "hid_devices", "libhakios-bt", "libhakios-airpods"
	};

	fprintf(out, "[Bluetooth / AirPods / Audio]\n");
	check_processes_list(out, bt_procs, sizeof(bt_procs) / sizeof(bt_procs[0]));
	fprintf(out, "-- Bluetooth & AirPods log lines --\n");
	print_filtered_lines(out, logbuf, src_name,
	    bt_pats, sizeof(bt_pats) / sizeof(bt_pats[0]), NULL, 0, 300);
	fprintf(out, "\n");
}

static void
dump_perf_section(FILE *out, const char *logbuf, const char *src_name)
{
	static const char *const perf_pats[] = {
		"HakiosMetal", "dgpu:", "MiniIOMobileFramebuffer", "cputop:",
		"thermal:", "tl: h", "scmi", "SMMU", "nmv2", "dd: showing",
		"Aweme", "render pipeline", "preemption", "guard", "ramfs", "ufs"
	};
	static const char *const perf_excls[] = {
		"the last swap", "of those us", "hakios-iconagent"
	};

	fprintf(out, "[Performance / GPU / Thermal / Framebuffer]\n");
	dump_full_telemetry_header(out);
	fprintf(out, "-- Performance & stutter log lines --\n");
	print_filtered_lines(out, logbuf, src_name,
	    perf_pats, sizeof(perf_pats) / sizeof(perf_pats[0]),
	    perf_excls, sizeof(perf_excls) / sizeof(perf_excls[0]), 350);
	fprintf(out, "\n");
}

/* r90: dump the tail of a small text log (used by the Freeform diagnostics section) */
static void
dump_text_file_tail(FILE *out, const char *path, size_t tail_bytes)
{
	FILE *f = fopen(path, "rb");
	if (!f) {
		fprintf(out, "-- %s: (not found) --\n", path);
		return;
	}
	long sz = 0;
	if (fseek(f, 0, SEEK_END) == 0) {
		sz = ftell(f);
	}
	if (sz < 0) {
		sz = 0;
	}
	long start = ((size_t)sz > tail_bytes) ? (long)((size_t)sz - tail_bytes) : 0;
	(void)fseek(f, start, SEEK_SET);
	fprintf(out, "-- %s (%ld bytes, showing from offset %ld) --\n", path, sz, start);
	char buf[4096];
	size_t n;
	while ((n = fread(buf, 1, sizeof(buf), f)) > 0) {
		(void)fwrite(buf, 1, n, out);
	}
	fclose(f);
	fputc('\n', out);
}

static void
dump_freeform_prefs(FILE *out, const char *path)
{
	FILE *f = fopen(path, "rb");
	if (!f) {
		fprintf(out, "-- %s: (not found) --\n", path);
		return;
	}
	char head[8] = {0};
	size_t hn = fread(head, 1, sizeof(head), f);
	fclose(f);
	if (hn >= 6 && memcmp(head, "bplist", 6) == 0) {
		fprintf(out, "-- %s: (binary plist; see runtime log for effective values) --\n", path);
		return;
	}
	dump_text_file_tail(out, path, 4096);
}

static void
dump_freeform_section(FILE *out, const char *logbuf, const char *src_name)
{
	static const char *const ff_procs[] = { "SpringBoard", "backboardd", "Preferences" };
	static const char *const ff_pats[] = {
		"freeform", "edgeback", "rear-cc", "front app", "SpringBoard",
		"backboardd", "syna-touch", "goodix", "buttons:"
	};
	static const char *const ff_excls[] = {
		"hakios-iconagent", "MiniIOMobileFramebuffer"
	};

	fprintf(out, "[Floating Window / Touch / UI Interaction]\n");
	fprintf(out, "  libhakios-freeform.dylib: %s\n",
	    access("/hakios/lib/libhakios-freeform.dylib", R_OK) == 0 ? "present" : "MISSING");
	fprintf(out, "  libhakios-edgeback.dylib: %s\n",
	    access("/hakios/lib/libhakios-edgeback.dylib", R_OK) == 0 ? "present" : "MISSING");
	check_processes_list(out, ff_procs, sizeof(ff_procs) / sizeof(ff_procs[0]));
	fprintf(out, "-- Freeform / SpringBoard / Touch log lines --\n");
	print_filtered_lines(out, logbuf, src_name,
	    ff_pats, sizeof(ff_pats) / sizeof(ff_pats[0]),
	    ff_excls, sizeof(ff_excls) / sizeof(ff_excls[0]), 300);
	fprintf(out, "\n");
	/* r90: pull the Freeform plist, probe report and runtime log (console mirror was added in freeform_scene.m) */
	fprintf(out, "-- Freeform preferences --\n");
	dump_freeform_prefs(out, "/var/mobile/Library/Preferences/com.hakios.freeform.plist");
	fprintf(out, "-- Freeform runtime log (tail 8 KB) --\n");
	dump_text_file_tail(out, "/var/mobile/tmp/hakios-freeform.log", 8192);
	fprintf(out, "-- Freeform probe report (tail 8 KB) --\n");
	dump_text_file_tail(out, "/var/mobile/tmp/hakios-freeform-probe.log", 8192);
	fprintf(out, "\n");
}

static void
dump_carplay_section(FILE *out, const char *logbuf, const char *src_name)
{
	static const char *const cp_procs[] = {
		"wifip2pd", "airplayd", "carkitd", "caraccessoryd", "accessoryd"
	};
	static const char *const cp_pats[] = {
		"airplayd", "carkit", "carplay", "awdl", "wifip2p",
		"accessoryd", "ExternalAccessory", "caraccessory", "mdns"
	};

	fprintf(out, "[CarPlay / AirDrop / AWDL]\n");
	check_awdl_iface(out);
	check_processes_list(out, cp_procs, sizeof(cp_procs) / sizeof(cp_procs[0]));
	fprintf(out, "-- CarPlay & AWDL log lines --\n");
	print_filtered_lines(out, logbuf, src_name,
	    cp_pats, sizeof(cp_pats) / sizeof(cp_pats[0]), NULL, 0, 300);
	fprintf(out, "\n");
}

static void
check_anisetted_health(FILE *out, char *summary, size_t sum_cap)
{
	if (summary && sum_cap) {
		snprintf(summary, sum_cap, "unreachable");
	}
	int fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd < 0) {
		fprintf(out, "  127.0.0.1:6969/health: socket() failed (errno=%d)\n", errno);
		return;
	}
	int flags = fcntl(fd, F_GETFL, 0);
	if (flags >= 0) {
		(void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
	}
	struct sockaddr_in sin;
	memset(&sin, 0, sizeof(sin));
	sin.sin_family = AF_INET;
	sin.sin_port = htons(6969);
	sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

	int rc = connect(fd, (struct sockaddr *)&sin, sizeof(sin));
	if (rc < 0 && errno != EINPROGRESS) {
		fprintf(out, "  127.0.0.1:6969/health: connect failed (errno=%d)\n", errno);
		close(fd);
		return;
	}
	struct pollfd pf = { .fd = fd, .events = POLLOUT };
	if (poll(&pf, 1, 800) <= 0) {
		fprintf(out, "  127.0.0.1:6969/health: connect timeout\n");
		close(fd);
		return;
	}
	int soerr = 0;
	socklen_t slen = sizeof(soerr);
	if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &slen) != 0 || soerr != 0) {
		fprintf(out, "  127.0.0.1:6969/health: refused/error (%d)\n", soerr);
		close(fd);
		return;
	}

	const char *req = "GET /health HTTP/1.0\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
	(void)send(fd, req, strlen(req), 0);

	char resp[512];
	size_t rlen = 0;
	pf.events = POLLIN;
	while (rlen + 1 < sizeof(resp) && poll(&pf, 1, 800) > 0) {
		ssize_t n = recv(fd, resp + rlen, sizeof(resp) - 1 - rlen, 0);
		if (n <= 0) {
			break;
		}
		rlen += (size_t)n;
	}
	close(fd);
	resp[rlen] = '\0';

	if (rlen == 0) {
		fprintf(out, "  127.0.0.1:6969/health: empty response\n");
		return;
	}
	/* Extract HTTP status line + body */
	char *body = strstr(resp, "\r\n\r\n");
	char status_line[128] = {0};
	const char *cr = strstr(resp, "\r\n");
	size_t sl = cr ? (size_t)(cr - resp) : strlen(resp);
	if (sl >= sizeof(status_line)) {
		sl = sizeof(status_line) - 1;
	}
	memcpy(status_line, resp, sl);
	status_line[sl] = '\0';
	if (body) {
		body += 4;
		/* trim trailing newlines */
		size_t bl = strlen(body);
		while (bl > 0 && (body[bl - 1] == '\r' || body[bl - 1] == '\n')) {
			body[--bl] = '\0';
		}
		fprintf(out, "  127.0.0.1:6969/health: %s | %s\n", status_line, body);
		if (summary && sum_cap) {
			snprintf(summary, sum_cap, "%s %s", status_line, body);
		}
	} else {
		fprintf(out, "  127.0.0.1:6969/health: %s\n", status_line);
		if (summary && sum_cap) {
			snprintf(summary, sum_cap, "%s", status_line);
		}
	}
}

static void
check_processes(FILE *out)
{
	static const char *const targets[] = {
		"redwood_anisett", "redwood_anisetted", "akd",
		"wifip2pd", "accessoryd", "caraccessoryd", "carkitd",
		"bluetoothd", "dropbear"
	};
	int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
	size_t sz = 0;
	if (sysctl(mib, 4, NULL, &sz, NULL, 0) != 0 || sz == 0) {
		fprintf(out, "  processes: sysctl KERN_PROC_ALL failed\n");
		return;
	}
	sz += sz / 8 + 4096;
	struct kinfo_proc *procs = malloc(sz);
	if (!procs) {
		return;
	}
	if (sysctl(mib, 4, procs, &sz, NULL, 0) != 0) {
		free(procs);
		fprintf(out, "  processes: sysctl read failed\n");
		return;
	}
	size_t count = sz / sizeof(struct kinfo_proc);
	fprintf(out, "  daemons:\n");
	int found = 0;
	for (size_t i = 0; i < count; i++) {
		const char *comm = procs[i].kp_proc.p_comm;
		for (size_t t = 0; t < sizeof(targets) / sizeof(targets[0]); t++) {
			if (strncmp(comm, targets[t], MAXCOMLEN) == 0) {
				fprintf(out, "    pid=%-6d %s\n", (int)procs[i].kp_proc.p_pid, comm);
				found++;
				break;
			}
		}
	}
	if (!found) {
		fprintf(out, "    (none of target daemons running)\n");
	}
	free(procs);
}

static void
check_awdl_iface(FILE *out)
{
	struct ifaddrs *ifa = NULL;
	if (getifaddrs(&ifa) != 0 || !ifa) {
		fprintf(out, "  awdl0: getifaddrs failed\n");
		return;
	}
	bool seen = false;
	for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
		if (!p->ifa_name || strcmp(p->ifa_name, "awdl0") != 0) {
			continue;
		}
		if (!seen) {
			fprintf(out, "  awdl0: flags=%#x (%s%s)\n",
			        p->ifa_flags,
			        (p->ifa_flags & IFF_UP) ? "UP" : "DOWN",
			        (p->ifa_flags & IFF_RUNNING) ? ",RUNNING" : "");
			seen = true;
		}
		if (p->ifa_addr && p->ifa_addr->sa_family == AF_INET6) {
			char ip[INET6_ADDRSTRLEN];
			struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)p->ifa_addr;
			if (inet_ntop(AF_INET6, &s6->sin6_addr, ip, sizeof(ip))) {
				fprintf(out, "    inet6 %s\n", ip);
			}
		}
	}
	if (!seen) {
		fprintf(out, "  awdl0: interface not present\n");
	}
	freeifaddrs(ifa);
}

static void
probe_ir_dev(FILE *out, bool do_probe, char *summary, size_t sum_cap)
{
	if (summary && sum_cap) {
		snprintf(summary, sum_cap, "not_open");
	}
	struct stat st;
	if (stat(HAKIOS_IR_DEV_PATH, &st) != 0) {
		fprintf(out, "  %s: MISSING (errno=%d)\n", HAKIOS_IR_DEV_PATH, errno);
		if (summary && sum_cap) {
			snprintf(summary, sum_cap, "missing");
		}
		return;
	}
	fprintf(out, "  %s: present mode=%04o\n", HAKIOS_IR_DEV_PATH, (unsigned)(st.st_mode & 07777));
	int fd = open(HAKIOS_IR_DEV_PATH, O_RDWR);
	if (fd < 0) {
		fprintf(out, "  open(%s) failed: %s\n", HAKIOS_IR_DEV_PATH, strerror(errno));
		return;
	}
	if (do_probe) {
		struct hakios_ir_probe pi;
		memset(&pi, 0, sizeof(pi));
		if (ioctl(fd, HAKIOS_IR_IOC_PROBE, &pi) == 0) {
			fprintf(out,
			        "  probe: step=%u mode=%u fw=%#x ifdis=%#x dmaid=%#x hw0=%#x qup=%#x\n"
			        "         clk=%uHz div=%u sel=%u smmu=%u(bank%u) gpio83=%#x gpio173=%#x/%#x err=%d\n",
			        pi.step, pi.tx_mode, pi.fw_rev, pi.if_disable, pi.dma_if_en,
			        pi.hw_param_0, pi.qup_hw_ver, pi.clk_hz, pi.clk_div, pi.clk_sel,
			        pi.smmu_ok, pi.smmu_bank, pi.gpio83_cfg, pi.gpio173_cfg, pi.gpio173_io,
			        pi.last_errno);
			if (summary && sum_cap) {
				snprintf(summary, sum_cap,
				         "step=%u mode=%u fw=%#x clk=%u/%u smmu=%u g83=%#x g173=%#x/%#x err=%d",
				         pi.step, pi.tx_mode, pi.fw_rev, pi.clk_hz, pi.clk_div,
				         pi.smmu_ok, pi.gpio83_cfg, pi.gpio173_cfg, pi.gpio173_io,
				         pi.last_errno);
			}
		} else {
			fprintf(out, "  probe: ioctl failed: %s\n", strerror(errno));
		}
	}
	struct hakios_ir_status stinfo;
	memset(&stinfo, 0, sizeof(stinfo));
	if (ioctl(fd, HAKIOS_IR_IOC_GET_STATUS, &stinfo) == 0) {
		fprintf(out,
		        "  status: state=%u mode=%u sent=%u err_cnt=%u last_us=%u last_words=%u last_err=%d irq=%#x\n",
		        stinfo.state, stinfo.tx_mode, stinfo.frames_sent, stinfo.errors,
		        stinfo.last_tx_us, stinfo.last_words, stinfo.last_errno, stinfo.last_irq_stat);
	}
	close(fd);
}

static void
dump_fp_sysctls(FILE *out, char *last_gfus, size_t last_cap)
{
	int32_t ready = -1, shm_mode = -1;
	uint32_t ta_obj = 0, start_err = 0, ver_err = 0, spi_err = 0, spi_val = 0;
	uint64_t time_ops = 0, rpmb_blk = 0, fs_blk = 0, gpfs_blk = 0;
	size_t sz;

	sz = sizeof(ready);    (void)sysctlbyname("kern.hakios.qtee_ready", &ready, &sz, NULL, 0);
	sz = sizeof(shm_mode); (void)sysctlbyname("kern.hakios.qtee_shm_mode", &shm_mode, &sz, NULL, 0);
	sz = sizeof(ta_obj);   (void)sysctlbyname("kern.hakios.qtee_last_ta_obj", &ta_obj, &sz, NULL, 0);
	sz = sizeof(start_err);(void)sysctlbyname("kern.hakios.gfus_start_err", &start_err, &sz, NULL, 0);
	sz = sizeof(ver_err);  (void)sysctlbyname("kern.hakios.gfus_ver_err", &ver_err, &sz, NULL, 0);
	sz = sizeof(spi_err);  (void)sysctlbyname("kern.hakios.gfus_spi_err", &spi_err, &sz, NULL, 0);
	sz = sizeof(spi_val);  (void)sysctlbyname("kern.hakios.gfus_spi_val", &spi_val, &sz, NULL, 0);
	sz = sizeof(time_ops); (void)sysctlbyname("kern.hakios.qtee_time_ops", &time_ops, &sz, NULL, 0);
	sz = sizeof(rpmb_blk); (void)sysctlbyname("kern.hakios.qtee_rpmb_blocked", &rpmb_blk, &sz, NULL, 0);
	sz = sizeof(fs_blk);   (void)sysctlbyname("kern.hakios.qtee_fs_blocked", &fs_blk, &sz, NULL, 0);
	sz = sizeof(gpfs_blk); (void)sysctlbyname("kern.hakios.qtee_gpfs_blocked", &gpfs_blk, &sz, NULL, 0);

	fprintf(out, "  sysctls: qtee_ready=%d shm_mode=%d ta_obj=%u\n", ready, shm_mode, ta_obj);
	fprintf(out, "           start_err=%u ver_err=%u spi_err=%u spi_val=%#x\n",
	        start_err, ver_err, spi_err, spi_val);
	fprintf(out, "           time_ops=%llu rpmb_blk=%llu fs_blk=%llu gpfs_blk=%llu\n",
	        (unsigned long long)time_ops, (unsigned long long)rpmb_blk,
	        (unsigned long long)fs_blk, (unsigned long long)gpfs_blk);

	char summary[512] = {0};
	sz = sizeof(summary) - 1;
	if (sysctlbyname("kern.hakios.gfus_summary", summary, &sz, NULL, 0) == 0 && summary[0]) {
		fprintf(out, "  gfus_summary: %s\n", summary);
		if (last_gfus && last_cap > 0) {
			snprintf(last_gfus, last_cap, "%s", summary);
		}
	}
	char stages[512] = {0};
	sz = sizeof(stages) - 1;
	if (sysctlbyname("kern.hakios.gfus_stages", stages, &sz, NULL, 0) == 0 && stages[0]) {
		fprintf(out, "  gfus_stages: %s\n", stages);
	}
	char stage_cb[512] = {0};
	sz = sizeof(stage_cb) - 1;
	if (sysctlbyname("kern.hakios.gfus_stage_cb", stage_cb, &sz, NULL, 0) == 0 && stage_cb[0]) {
		fprintf(out, "  gfus_stage_cb: %s\n", stage_cb);
	}

	sz = 0;
	if (sysctlbyname("kern.hakios.gfus_log", NULL, &sz, NULL, 0) == 0 && sz > 1) {
		size_t alloc_sz = sz < 32768 ? sz + 16 : 32768;
		char *logbuf = calloc(1, alloc_sz);
		if (logbuf) {
			size_t got = alloc_sz - 1;
			if (sysctlbyname("kern.hakios.gfus_log", logbuf, &got, NULL, 0) == 0 && logbuf[0]) {
				fprintf(out, "-- persistent kern.hakios.gfus_log (%zu bytes) --\n", strlen(logbuf));
				fprintf(out, "%s", logbuf);
				if (logbuf[strlen(logbuf) - 1] != '\n') {
					fprintf(out, "\n");
				}
			} else {
				fprintf(out, "  (kern.hakios.gfus_log empty)\n");
			}
			free(logbuf);
		}
	} else {
		fprintf(out, "  (kern.hakios.gfus_log unavailable or empty)\n");
	}
}

static void
dump_file_tail(FILE *out, const char *label, const char *path, size_t max_lines)
{
	FILE *fp = fopen(path, "r");
	if (!fp) {
		fprintf(out, "  %s (%s): not present\n", label, path);
		return;
	}
	fseek(fp, 0, SEEK_END);
	long flen = ftell(fp);
	if (flen <= 0) {
		fclose(fp);
		fprintf(out, "  %s (%s): empty (0 bytes)\n", label, path);
		return;
	}
	size_t read_sz = (size_t)(flen > 65536 ? 65536 : flen);
	fseek(fp, flen - (long)read_sz, SEEK_SET);
	char *buf = malloc(read_sz + 1);
	if (!buf) {
		fclose(fp);
		return;
	}
	size_t got = fread(buf, 1, read_sz, fp);
	fclose(fp);
	buf[got] = '\0';

	/* Count lines and locate tail start */
	size_t total = 0;
	for (size_t i = 0; i < got; i++) {
		if (buf[i] == '\n') total++;
	}
	const char *start = buf;
	if (total > max_lines) {
		size_t skip = total - max_lines;
		for (size_t i = 0; i < got && skip > 0; i++) {
			if (buf[i] == '\n') {
				skip--;
				start = buf + i + 1;
			}
		}
	}
	fprintf(out, "-- %s (%s, %ld bytes, last <=%zu lines) --\n", label, path, flen, max_lines);
	fprintf(out, "%s", start);
	if (got > 0 && buf[got - 1] != '\n') {
		fputc('\n', out);
	}
	free(buf);
}

static void
dump_store_and_hw_summary(FILE *out)
{
	char sbuf[512];
	size_t sz;

	fprintf(out, "[4. App Store / sapd / Cache / Iris4]\n");
	memset(sbuf, 0, sizeof(sbuf));
	sz = sizeof(sbuf) - 1;
	if (sysctlbyname("kern.hakios.iris_summary", sbuf, &sz, NULL, 0) == 0 && sbuf[0]) {
		fprintf(out, "  iris_summary: %s\n", sbuf);
	}
	memset(sbuf, 0, sizeof(sbuf));
	sz = sizeof(sbuf) - 1;
	if (sysctlbyname("kern.ramfs_rcache_stats", sbuf, &sz, NULL, 0) == 0 && sbuf[0]) {
		fprintf(out, "  ramfs_rcache: %s\n", sbuf);
	}
	dump_file_tail(out, "appstore-diag", "/private/var/tmp/hakios-appstore-diag.log", 80);
	dump_file_tail(out, "sapd.log", "/var/sapd.log", 60);
	fprintf(out, "\n");
}

static void
dump_full_telemetry_header(FILE *out)
{
	char sbuf[512];
	size_t sz;
	uint64_t u64 = 0;
	uint32_t u32 = 0;

	fprintf(out, "-- Persistent Kernel Telemetry Snapshot (survives boot_log ring wrap) --\n");
	static const char *const str_keys[] = {
		"kern.hakios.iris_summary",
		"kern.hakios.gfus_summary",
		"kern.hakios.gfus_stages",
		"kern.hakios.gfus_stage_cb",
		"kern.ramfs_rcache_stats",
	};
	for (size_t i = 0; i < sizeof(str_keys) / sizeof(str_keys[0]); i++) {
		memset(sbuf, 0, sizeof(sbuf));
		sz = sizeof(sbuf) - 1u;
		if (sysctlbyname(str_keys[i], sbuf, &sz, NULL, 0) == 0 && sbuf[0]) {
			fprintf(out, "  %s: %s\n", str_keys[i], sbuf);
		} else {
			fprintf(out, "  %s: (unavailable)\n", str_keys[i]);
		}
	}
	uint64_t reqs = 0, bytes = 0, wait_us = 0, inflight = 0, errs = 0;
	sz = sizeof(u64); if (sysctlbyname("kern.hakios.ufs_native_requests", &u64, &sz, NULL, 0) == 0) reqs = u64;
	sz = sizeof(u64); if (sysctlbyname("kern.hakios.ufs_native_bytes", &u64, &sz, NULL, 0) == 0) bytes = u64;
	sz = sizeof(u64); if (sysctlbyname("kern.hakios.ufs_native_wait_us", &u64, &sz, NULL, 0) == 0) wait_us = u64;
	sz = sizeof(u64); if (sysctlbyname("kern.hakios.ufs_native_most_in_flight", &u64, &sz, NULL, 0) == 0) inflight = u64;
	sz = sizeof(u64); if (sysctlbyname("kern.hakios.ufs_native_errors", &u64, &sz, NULL, 0) == 0) errs = u64;
	sz = sizeof(u32); (void)sysctlbyname("kern.hakios.gpu_dropped", &u32, &sz, NULL, 0);
	fprintf(out, "  ufs_native: reqs=%llu bytes=%llu (%.1f MB) wait_us=%llu (avg %llu us) max_inflight=%llu errs=%llu | gpu_dropped=%u\n",
	    (unsigned long long)reqs, (unsigned long long)bytes, (double)bytes / (1024.0 * 1024.0),
	    (unsigned long long)wait_us, reqs > 0 ? (unsigned long long)(wait_us / reqs) : 0ULL,
	    (unsigned long long)inflight, (unsigned long long)errs, u32);
	/* Append tail of persistent kern.hakios.gfus_log (<=40 lines) so early FP probe details survive long uptimes */
	sz = 0;
	if (sysctlbyname("kern.hakios.gfus_log", NULL, &sz, NULL, 0) == 0 && sz > 1u) {
		char *gbuf = calloc(1, sz + 16u);
		if (gbuf != NULL) {
			size_t got = sz + 15u;
			if (sysctlbyname("kern.hakios.gfus_log", gbuf, &got, NULL, 0) == 0 && gbuf[0]) {
				size_t len = strlen(gbuf);
				size_t lines = 0;
				const char *p = gbuf + len;
				while (p > gbuf) {
					p--;
					if (*p == '\n' && ++lines > 40u) {
						p++;
						break;
					}
				}
				fprintf(out, "-- persistent kern.hakios.gfus_log (tail <=40 lines of %zu B) --\n%s", len, p);
				if (len > 0 && gbuf[len - 1u] != '\n') {
					fputc('\n', out);
				}
			}
			free(gbuf);
		}
	}
	fprintf(out, "-- end telemetry snapshot --\n");
}

static void
dump_full_boot_log(FILE *out, bool raw)
{
	size_t sz = 0;
	if (sysctlbyname("kern.hakios.boot_log", NULL, &sz, NULL, 0) != 0 || sz == 0) {
		fprintf(out, "  (kern.hakios.boot_log unavailable on this kernel; rebuild boot_b r69+)\n");
		return;
	}
	size_t cap = sz + 65536u;
	if (cap > 2u * 1024u * 1024u) {
		cap = 2u * 1024u * 1024u;
	}
	char *buf = malloc(cap);
	if (!buf) {
		fprintf(out, "  (malloc %zu failed)\n", cap);
		return;
	}
	size_t got = cap - 1u;
	if (sysctlbyname("kern.hakios.boot_log", buf, &got, NULL, 0) != 0) {
		fprintf(out, "  (sysctlbyname kern.hakios.boot_log failed: errno=%d)\n", errno);
		free(buf);
		return;
	}
	while (got > 0 && buf[got - 1u] == '\0') {
		got--;
	}
	if (!raw) {
		fprintf(out, "-- kern.hakios.boot_log (%zu bytes, matches boot_b IOSHLOG2) --\n", got);
	}
	(void)fwrite(buf, 1u, got, out);
	if (got > 0 && buf[got - 1u] != '\n') {
		fputc('\n', out);
	}
	free(buf);
}

static int
gfus_ctl_write(const char *cmd)
{
	return sysctlbyname("kern.hakios.gfus_cmd", NULL, NULL,
	    (void *)cmd, strlen(cmd) + 1u);
}

static void
dump_gfus_log_full(FILE *out)
{
	size_t sz = 0;
	if (sysctlbyname("kern.hakios.gfus_log", NULL, &sz, NULL, 0) == 0 && sz > 1u) {
		char *logbuf = calloc(1, sz + 16u);
		if (logbuf != NULL) {
			size_t got = sz + 15u;
			if (sysctlbyname("kern.hakios.gfus_log", logbuf, &got, NULL, 0) == 0) {
				size_t len = strlen(logbuf);
				fprintf(out, "%s", logbuf);
				if (len > 0 && logbuf[len - 1u] != '\n') {
					fputc('\n', out);
				}
			} else {
				fprintf(out, "(read kern.hakios.gfus_log failed: errno=%d %s)\n",
				    errno, strerror(errno));
			}
			free(logbuf);
			return;
		}
	}
	fprintf(out, "(kern.hakios.gfus_log unavailable or empty)\n");
}

/*
 * Fixed, argument-free on-device fingerprint reprobe for Settings UI.
 * Never accepts any user-supplied string; sends only the hardcoded read-only
 * allowlisted sequence matching qtee8_probe_thread() / qtee8_ctl_cmd_allowed(),
 * and always executes "close" to power down and unload the TA.
 */
static int
run_gfus_reprobe(FILE *out, uid_t real_uid)
{
	time_t now = time(NULL);
	struct tm tm_now;
	localtime_r(&now, &tm_now);
	char ts[64];
	strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tm_now);

	fprintf(out, "=== Hyper-IOS FP Reprobe (%s) [uid=%u euid=%u] ===\n",
	    ts, (unsigned)real_uid, (unsigned)geteuid());

	if (gfus_ctl_write("clear") == 0) {
		fprintf(out, "  [clear] ok\n");
	} else {
		int e = errno;
		fprintf(out, "  [clear] FAILED: errno=%d (%s)\n", e, strerror(e));
	}

	bool opened = false;
	if (gfus_ctl_write("open") == 0) {
		opened = true;
		fprintf(out, "  [open] ok\n");
	} else {
		int e = errno;
		fprintf(out, "  [open] FAILED: errno=%d (%s) — skipping probe commands & close\n",
		    e, strerror(e));
	}

	if (opened) {
		if (gfus_ctl_write("hw") == 0) {
			fprintf(out, "  [hw] ok\n");
		} else {
			int e = errno;
			fprintf(out, "  [hw] FAILED: errno=%d (%s)\n", e, strerror(e));
		}

		uint64_t sec = (now >= 1700000000) ? (uint64_t)now : 1767000000ULL;
		char sdi_cmd[96];
		snprintf(sdi_cmd, sizeof(sdi_cmd), "cmd 1002 0 0x28 0x20=0x%x 0x24=0x%x",
		    (unsigned)(sec & 0xffffffffULL), (unsigned)(sec >> 32));

		struct gfus_step {
			const char *name;
			const char *cmd;
		};
		const struct gfus_step steps[] = {
			{ "baseInit (1000/2)",     "cmd 1000 2 0x100" },
			{ "hwReset (1002/12)",     "cmd 1002 12 0x20" },
			/* r116 A/B control: back-to-back 1002/12 BEFORE usi. If this still returns
			 * 0x410 while hwReset-post returns 0, H1 (0xba7758 project name filled by
			 * usi) is proven; if it returns 0, H2 (0xa97266 cache shadow) wins. */
			{ "hwReset-repeat (1002/12)", "cmd 1002 12 0x20" },
			{ "post-reset hw",         "hw" },
			{ "sdi (1002/0)",          sdi_cmd },
			{ "getVersion (1010/105)", "cmd 1010 105 0x1f0" },
			{ "det (1002/1)",          "cmd 1002 1 0x30" },
			{ "usi (1002/2)",          "cmd 1002 2 0x118 0xc0=0x73706f70 0xc4=0x656c6369 0x100=0x0" },
			{ "post-init hw",          "hw" },
			{ "detp (1002/1)",         "cmd 1002 1 0x30" },
			{ "hwReset-post (1002/12)","cmd 1002 12 0x20" },
			{ "spiTest (1003/3)",      "cmd 1003 3 0xbc" },
			{ "startTap (1000/10)",    "cmd 1000 10 0x120" },
		};
		for (size_t i = 0; i < sizeof(steps) / sizeof(steps[0]); i++) {
			if (gfus_ctl_write(steps[i].cmd) == 0) {
				fprintf(out, "  [%s] ok\n", steps[i].name);
			} else {
				int e = errno;
				fprintf(out, "  [%s] FAILED: errno=%d (%s)\n",
				    steps[i].name, e, strerror(e));
			}
		}

		/* Always power down & unload TA once open succeeded. */
		if (gfus_ctl_write("close") == 0) {
			fprintf(out, "  [close] ok\n");
		} else {
			int e = errno;
			fprintf(out, "  [close] FAILED: errno=%d (%s)\n", e, strerror(e));
		}
	}

	fprintf(out, "\n-- kern.hakios.gfus_log --\n");
	dump_gfus_log_full(out);
	return opened ? 0 : 1;
}

int
main(int argc, char **argv)
{
	uid_t real_uid = getuid();
	(void)setuid(0);
	(void)setgid(0);

	const char *section = "all";
	const char *gfus_cmd = NULL;
	bool gfus_reprobe = false;
	bool do_probe = true;
	bool to_console = false;
	bool raw = false;
	for (int i = 1; i < argc; i++) {
		if (strcmp(argv[i], "--section") == 0 && i + 1 < argc) {
			section = argv[++i];
		} else if (strcmp(argv[i], "--gfus-cmd") == 0 && i + 1 < argc) {
			gfus_cmd = argv[++i];
		} else if (strcmp(argv[i], "--gfus-reprobe") == 0) {
			gfus_reprobe = true;
		} else if (strcmp(argv[i], "--no-probe") == 0) {
			do_probe = false;
		} else if (strcmp(argv[i], "--to-console") == 0) {
			to_console = true;
		} else if (strcmp(argv[i], "--raw") == 0) {
			raw = true;
		}
	}

	if (gfus_cmd != NULL) {
		if (real_uid != 0) {
			fprintf(stderr, "hakios-diag: --gfus-cmd requires real uid 0 (SSH root)\n");
			return 1;
		}
		if (sysctlbyname("kern.hakios.gfus_cmd", NULL, NULL,
		    (void *)gfus_cmd, strlen(gfus_cmd) + 1u) != 0) {
			fprintf(stderr, "hakios-diag: gfus_cmd '%s' failed: errno=%d (%s)\n",
			    gfus_cmd, errno, strerror(errno));
			return 1;
		}
		printf("ok: gfus_cmd=%s\n", gfus_cmd);
		size_t sz = 0;
		if (sysctlbyname("kern.hakios.gfus_log", NULL, &sz, NULL, 0) == 0 && sz > 1) {
			char *logbuf = calloc(1, sz + 16);
			if (logbuf != NULL) {
				size_t got = sz + 15;
				if (sysctlbyname("kern.hakios.gfus_log", logbuf, &got, NULL, 0) == 0) {
					printf("%s\n", logbuf);
				}
				free(logbuf);
			}
		}
		return 0;
	}

	if (gfus_reprobe) {
		return run_gfus_reprobe(stdout, real_uid);
	}

	bool want_full = (strcmp(section, "full") == 0);
	if (want_full) {
		if (!raw) {
			time_t now = time(NULL);
			struct tm tm_now;
			localtime_r(&now, &tm_now);
			char ts[64];
			strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tm_now);
			printf("=== Hyper-IOS Full Boot Log (%s) ===\n", ts);
			dump_full_telemetry_header(stdout);
		}
		dump_full_boot_log(stdout, raw);
		return 0;
	}

	bool want_all      = (strcmp(section, "all") == 0);
	bool want_fp       = (want_all || strcmp(section, "fp") == 0);
	bool want_ir       = (want_all || strcmp(section, "ir") == 0);
	bool want_net      = (want_all || strcmp(section, "net") == 0);
	bool want_wifi     = (strcmp(section, "wifi") == 0);
	bool want_bt       = (strcmp(section, "bt") == 0);
	bool want_perf     = (strcmp(section, "perf") == 0);
	bool want_freeform = (strcmp(section, "freeform") == 0);
	bool want_carplay  = (strcmp(section, "carplay") == 0);

	time_t now = time(NULL);
	struct tm tm_now;
	localtime_r(&now, &tm_now);
	char ts[64];
	strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tm_now);

	char bootargs[1536] = {0};
	size_t blen = sizeof(bootargs) - 1;
	if (sysctlbyname("kern.bootargs", bootargs, &blen, NULL, 0) != 0) {
		snprintf(bootargs, sizeof(bootargs), "(unavailable)");
	}

	printf("=== Hyper-IOS Diagnostics (%s) [%s] ===\n", ts, section);
	printf("bootargs: %s\n\n", bootargs);

	size_t dlen = 0;
	char *dmesg = (want_fp || want_ir || want_net) ? capture_dmesg(&dlen) : NULL;
	size_t bl_len = 0;
	char *bootlog = (want_wifi || want_bt || want_perf || want_freeform || want_carplay)
	    ? capture_boot_log_buf(&bl_len) : NULL;
	const char *log_src = bootlog ? bootlog : dmesg;
	const char *log_src_name = bootlog ? "kern.hakios.boot_log" : "dmesg";
	if ((want_wifi || want_bt || want_perf || want_freeform || want_carplay) && !bootlog && !dmesg) {
		dmesg = capture_dmesg(&dlen);
		log_src = dmesg;
		log_src_name = "dmesg";
	}
	char last_gfus[512] = {0};
	char ir_sum[256] = {0};
	char health_sum[192] = {0};

	if (want_wifi) {
		dump_wifi_section(stdout, log_src, log_src_name);
	}
	if (want_bt) {
		dump_bt_section(stdout, log_src, log_src_name);
	}
	if (want_perf) {
		dump_perf_section(stdout, log_src, log_src_name);
	}
	if (want_freeform) {
		dump_freeform_section(stdout, log_src, log_src_name);
	}
	if (want_carplay) {
		dump_carplay_section(stdout, log_src, log_src_name);
	}

	if (want_fp) {
		static const char *const fp_summary_pat[] = { "gfus_summary" };
		static const char *const fp_pats[] = {
			"gfus", "qtee_sm8850", "qtee8", "goodix", "fp_vdd", "fp_pin", "fp_gcc",
			"sensorDet", "usSensor", "spiTest", "bi2_raw", "det_raw", "usi_raw", "spi_raw", "loadFromRegion"
		};
		printf("[1. Fingerprint / QTEE (gfus_v1)]\n");
		dump_fp_sysctls(stdout, last_gfus, sizeof(last_gfus));
		printf("-- dmesg fallback (last 45 lines) --\n");
		char dmesg_sum[512] = {0};
		print_matching_lines(stdout, dmesg, fp_summary_pat, 1, 5, dmesg_sum, sizeof(dmesg_sum));
		if (!last_gfus[0] && dmesg_sum[0]) {
			snprintf(last_gfus, sizeof(last_gfus), "%s", dmesg_sum);
		}
		print_matching_lines(stdout, dmesg, fp_pats, sizeof(fp_pats) / sizeof(fp_pats[0]), 45, NULL, 0);
		printf("\n");
	}

	if (want_ir) {
		static const char *const ir_pats[] = { "hakios-ir" };
		printf("[2. Infrared (/dev/hakios-ir)]\n");
		probe_ir_dev(stdout, do_probe, ir_sum, sizeof(ir_sum));
		printf("-- dmesg --\n");
		print_matching_lines(stdout, dmesg, ir_pats, 1, 25, NULL, 0);
		printf("\n");
	}

	if (want_net) {
		static const char *const net_pats[] = {
			"awdl", "wifip2p", "redwood", "anisetted", "accessoryd", "carkitd"
		};
		printf("[3. 2FA / AWDL / Wireless CarPlay]\n");
		fprintf(stdout, "  libhakios-icloud.dylib: %s | disable_self_2fa: %s\n",
		        access("/hakios/lib/libhakios-icloud.dylib", R_OK) == 0 ? "present" : "MISSING",
		        access("/private/var/hakios_sapd/disable_self_2fa", F_OK) == 0 ? "YES (disabled)" : "no");
		check_anisetted_health(stdout, health_sum, sizeof(health_sum));
		check_awdl_iface(stdout);
		check_processes(stdout);
		printf("-- dmesg --\n");
		print_matching_lines(stdout, dmesg, net_pats, 6, 25, NULL, 0);
		printf("\n");
		dump_store_and_hw_summary(stdout);
	}

	if (to_console) {
		int cfd = open("/dev/console", O_WRONLY | O_NOCTTY | O_NONBLOCK);
		if (cfd >= 0) {
			char line[1024];
			int n = snprintf(line, sizeof(line),
			                 "hakios-diag: ts=%s | gfus=%s | ir=%s | 2fa=%s\n",
			                 ts,
			                 last_gfus[0] ? last_gfus : "none",
			                 ir_sum[0] ? ir_sum : "skip",
			                 health_sum[0] ? health_sum : "skip");
			if (n > 0) {
				(void)write(cfd, line, (size_t)(n < (int)sizeof(line) ? n : (int)sizeof(line)));
			}
			close(cfd);
		}
	}

	free(bootlog);
	free(dmesg);
	return 0;
}
