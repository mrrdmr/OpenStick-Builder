// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * ssreqd - QMI SSREQ (subsystem_request) server for mainline Linux on msm8916.
 *
 * Port of the SSREQ part of the Android vendor PM service ("pm-service",
 * vendor/qcom/proprietary/peripheral-manager).  The modem firmware
 * (core/debugtools/sys_m) asks the APSS side to restart the modem via the
 * SSREQ QMI service (service id 0x35, instance 0x10, version 1).  On mainline
 * Linux nobody provides that service, so the firmware falls back to
 * ERR_FATAL("THIS IS INTENTIONAL RESET, NO RAMDUMP EXPECTED") and relies on
 * remoteproc recovery.  This daemon implements the three SSREQ requests so
 * the firmware takes its graceful path instead:
 *
 *   0x20 system_shutdown       -> reply, indication(SERVICED), poweroff
 *   0x21 system_restart        -> reply, indication(SERVICED), reboot
 *   0x22 peripheral_restart    -> reply, indication(SERVICED), restart modem
 *
 * Framing (QRTR QMI, see libqrtr lib/qmi.c "struct qmi_header"):
 *   [type u8][txn_id u16 LE][msg_id u16 LE][msg_len u16 LE][TLV payload]
 *   type: 0 = QMI_REQUEST, 2 = QMI_RESPONSE, 4 = QMI_INDICATION
 *   TLV:  [type u8][len u16 LE][value]
 *   0x20/0x21/0x22 requests: TLV 0x01 len 4 = ss_client_id (u32 LE, MPSS=1)
 *   responses:               TLV 0x02 len 4 = {result u16 LE, error u16 LE}
 *   indications:             TLV 0x01 len 4 = status (u32 LE, 0 = SERVICED)
 *
 * QRTR service instance is encoded as (instance << 8) | version: for SSREQ
 * that is (0x10 << 8) | 0x01 = 0x1001 (matches qrtr-lookup columns
 * "Version 1, Instance 16").
 *
 * The modem is powered/restarted through remoteproc sysfs ("stop"/"start" on
 * /sys/class/remoteproc/remoteproc0/state) instead of the Android
 * powerup_node.
 */
#define _GNU_SOURCE

#include <dirent.h>
#include <endian.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/qrtr.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

/* SSREQ QMI constants (qmimsgs/ssreq/api/subsystem_request_v01.h) */
#define SSREQ_SERVICE_ID          0x35
#define SSREQ_VERSION_MAJOR       0x01
#define SSREQ_INSTANCE_APSS       0x10
/* QRTR encodes the QMI service instance as (instance << 8) | version. */
#define SSREQ_QRTR_INSTANCE       ((SSREQ_INSTANCE_APSS << 8) | SSREQ_VERSION_MAJOR)

#define SSREQ_MSG_SYSTEM_SHUTDOWN 0x20
#define SSREQ_MSG_SYSTEM_RESTART  0x21
#define SSREQ_MSG_PERIPH_RESTART  0x22

#define SSREQ_CLIENT_MPSS         1
#define SSREQ_STATUS_SERVICED     0

/* QMI message types (libqrtr include/libqrtr.h) */
#define QMI_REQUEST               0
#define QMI_RESPONSE              2
#define QMI_INDICATION            4

#define QMI_RESULT_SUCCESS        0
#define QMI_RESULT_FAILURE        1
#define QMI_ERR_NONE              0x0000
#define QMI_ERR_MALFORMED_MSG     0x0001
#define QMI_ERR_GENERAL           0x002E

#define TLV_SS_CLIENT_ID          0x01
#define TLV_RESP                  0x02
#define TLV_STATUS                0x01

/* mainline net/qrtr/af_qrtr.c: local nid is 1 */
#define QRTR_LOCAL_NODE           1

#define RPROC_CLASS_DIR           "/sys/class/remoteproc"
#define RPROC_NAME_DEFAULT        "4080000.remoteproc"
#define REPUBLISH_INTERVAL_MS     30000
#define PERIPH_RESTART_DELAY_MS   100

static volatile sig_atomic_t g_stop;
static const char *g_rproc_path;        /* -r override: full path to state */
static const char *g_rproc_name = RPROC_NAME_DEFAULT;
static char g_rproc_path_buf[512];
static const char *g_action_poweroff = "poweroff";
static const char *g_action_reboot = "reboot";
static bool g_dry_run;

static void logmsg(const char *fmt, ...)
{
	struct timespec ts;
	va_list ap;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	fprintf(stderr, "ssreqd[%ld.%03ld]: ", (long)ts.tv_sec, ts.tv_nsec / 1000000L);
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
}

static void log_hex(const char *what, const uint8_t *buf, size_t len)
{
	char line[3 * 32 + 1];
	size_t i, n = len < 32 ? len : 32;

	for (i = 0; i < n; i++)
		snprintf(line + 3 * i, 4, "%02x ", buf[i]);
	line[3 * n] = '\0';
	logmsg("%s (%zu bytes): %s%s", what, len, line, len > n ? "..." : "");
}

static void on_signal(int sig)
{
	(void)sig;
	g_stop = 1;
}

/* ---------------- QMI helpers ---------------- */

struct qmi_hdr {
	uint8_t type;
	uint16_t txn_id;
	uint16_t msg_id;
	uint16_t msg_len;
} __attribute__((packed));

static uint16_t rd16(const uint8_t *p)
{
	return (uint16_t)(p[0] | (p[1] << 8));
}

static void wr16(uint8_t *p, uint16_t v)
{
	p[0] = (uint8_t)(v & 0xff);
	p[1] = (uint8_t)(v >> 8);
}

/* Find a 4-byte TLV of the given type in the QMI payload. */
static int qmi_find_u32(const uint8_t *buf, size_t len, uint8_t tlv_type,
			uint32_t *out)
{
	size_t off = 0;

	while (off + 3 <= len) {
		uint8_t type = buf[off];
		uint16_t vlen = rd16(buf + off + 1);

		off += 3;
		if (off + vlen > len)
			return -1;
		if (type == tlv_type && vlen == 4) {
			*out = (uint32_t)buf[off] | ((uint32_t)buf[off + 1] << 8) |
			       ((uint32_t)buf[off + 2] << 16) |
			       ((uint32_t)buf[off + 3] << 24);
			return 0;
		}
		off += vlen;
	}
	return -1;
}

static int qmi_send(int fd, const struct sockaddr_qrtr *to, uint8_t type,
		    uint16_t txn_id, uint16_t msg_id, const uint8_t *tlv,
		    size_t tlv_len)
{
	uint8_t b[7 + 16];
	struct qmi_hdr *h = (struct qmi_hdr *)b;

	if (tlv_len > sizeof(b) - 7)
		return -1;
	h->type = type;
	wr16((uint8_t *)&h->txn_id, txn_id);
	wr16((uint8_t *)&h->msg_id, msg_id);
	wr16((uint8_t *)&h->msg_len, (uint16_t)tlv_len);
	memcpy(b + 7, tlv, tlv_len);

	if (sendto(fd, b, 7 + tlv_len, 0, (const struct sockaddr *)to,
		   sizeof(*to)) != (ssize_t)(7 + tlv_len)) {
		logmsg("send type=%u msg=0x%02x to %u:%u failed: %s", type,
		       msg_id, to->sq_node, to->sq_port, strerror(errno));
		return -1;
	}
	return 0;
}

static int qmi_send_resp(int fd, const struct sockaddr_qrtr *to, uint16_t txn,
			 uint16_t msg_id, uint16_t result, uint16_t error)
{
	uint8_t tlv[7] = { TLV_RESP, 4, 0, 0, 0, 0, 0 };

	wr16(tlv + 3, result);
	wr16(tlv + 5, error);
	return qmi_send(fd, to, QMI_RESPONSE, txn, msg_id, tlv, sizeof(tlv));
}

static int qmi_send_ind(int fd, const struct sockaddr_qrtr *to, uint16_t msg_id,
			uint32_t status)
{
	uint8_t tlv[7] = { TLV_STATUS, 4, 0, 0, 0, 0, 0 };

	tlv[3] = (uint8_t)(status & 0xff);
	tlv[4] = (uint8_t)((status >> 8) & 0xff);
	tlv[5] = (uint8_t)((status >> 16) & 0xff);
	tlv[6] = (uint8_t)((status >> 24) & 0xff);
	return qmi_send(fd, to, QMI_INDICATION, 0, msg_id, tlv, sizeof(tlv));
}

/* ---------------- QRTR ---------------- */

static int qrtr_publish(int fd, uint32_t node, uint32_t port)
{
	struct qrtr_ctrl_pkt pkt;
	struct sockaddr_qrtr to;

	memset(&pkt, 0, sizeof(pkt));
	pkt.cmd = htole32(QRTR_TYPE_NEW_SERVER);
	pkt.server.service = htole32(SSREQ_SERVICE_ID);
	pkt.server.instance = htole32(SSREQ_QRTR_INSTANCE);
	pkt.server.node = htole32(node);
	pkt.server.port = htole32(port);

	memset(&to, 0, sizeof(to));
	to.sq_family = AF_QIPCRTR;
	to.sq_node = QRTR_LOCAL_NODE;
	to.sq_port = QRTR_PORT_CTRL;

	if (sendto(fd, &pkt, sizeof(pkt), 0, (const struct sockaddr *)&to,
		   sizeof(to)) != (ssize_t)sizeof(pkt)) {
		logmsg("qrtr publish failed: %s", strerror(errno));
		return -1;
	}
	return 0;
}

/* ---------------- remoteproc restart ---------------- */

static int sysfs_write(const char *path, const char *val)
{
	int fd = open(path, O_WRONLY | O_CLOEXEC);
	ssize_t n;

	if (fd < 0) {
		logmsg("open %s for write failed: %s", path, strerror(errno));
		return -1;
	}
	n = write(fd, val, strlen(val));
	if (n != (ssize_t)strlen(val)) {
		logmsg("write \"%s\" to %s failed: %s", val, path,
		       n < 0 ? strerror(errno) : "short write");
		close(fd);
		return -1;
	}
	close(fd);
	return 0;
}

static int sysfs_read(const char *path, char *buf, size_t sz)
{
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	ssize_t n;

	if (fd < 0)
		return -1;
	n = read(fd, buf, sz - 1);
	close(fd);
	if (n < 0)
		return -1;
	buf[n] = '\0';
	while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r'))
		buf[--n] = '\0';
	return 0;
}

/* The remoteproc class instance number is not stable across boots (probe
 * order), so find the modem rproc by its platform device name. */
static const char *rproc_find_state_path(void)
{
	DIR *dir;
	struct dirent *de;

	if (g_rproc_path)
		return g_rproc_path;

	dir = opendir(RPROC_CLASS_DIR);
	if (!dir) {
		logmsg("opendir %s failed: %s", RPROC_CLASS_DIR,
		       strerror(errno));
		return NULL;
	}
	while ((de = readdir(dir)) != NULL) {
		char name_path[512], name[64], want[80];
		int fd;
		ssize_t n;
		size_t l;

		if (strncmp(de->d_name, "remoteproc", 10) != 0)
			continue;
		snprintf(name_path, sizeof(name_path), "%s/%.200s/name",
			 RPROC_CLASS_DIR, de->d_name);
		fd = open(name_path, O_RDONLY | O_CLOEXEC);
		if (fd < 0)
			continue;
		n = read(fd, name, sizeof(name) - 1);
		close(fd);
		if (n <= 0)
			continue;
		name[n] = '\0';
		for (l = (size_t)n; l > 0 &&
		     (name[l - 1] == '\n' || name[l - 1] == '\r'); l--)
			name[l - 1] = '\0';
		/* accept both "4080000.remoteproc" and "...:..." */
		snprintf(want, sizeof(want), "%s", g_rproc_name);
		if (strcmp(name, want) == 0 ||
		    strncmp(name, want, strlen(want)) == 0) {
			snprintf(g_rproc_path_buf, sizeof(g_rproc_path_buf),
				 "%s/%.200s/state", RPROC_CLASS_DIR,
				 de->d_name);
			closedir(dir);
			return g_rproc_path_buf;
		}
	}
	closedir(dir);
	logmsg("remoteproc \"%s\" not found in %s", g_rproc_name,
	       RPROC_CLASS_DIR);
	return NULL;
}

static int rproc_wait_state(const char *want, int timeout_ms)
{
	char buf[32];
	int waited = 0;

	if (!rproc_find_state_path())
		return -1;
	while (waited < timeout_ms) {
		if (sysfs_read(g_rproc_path, buf, sizeof(buf)) == 0 &&
		    strcmp(buf, want) == 0)
			return 0;
		usleep(50000);
		waited += 50;
	}
	if (sysfs_read(g_rproc_path, buf, sizeof(buf)) == 0)
		logmsg("timeout waiting for remoteproc state \"%s\" (state is \"%s\")",
		       want, buf);
	else
		logmsg("timeout waiting for remoteproc state \"%s\"", want);
	return -1;
}

static void restart_modem(void)
{
	const char *path = rproc_find_state_path();

	if (!path) {
		logmsg("cannot find modem remoteproc, aborting restart");
		return;
	}
	g_rproc_path = path;
	logmsg("restarting modem via %s", g_rproc_path);

	if (sysfs_write(g_rproc_path, "stop") < 0)
		return;
	if (rproc_wait_state("offline", 3000) < 0)
		return;

	/* The firmware trips a critical error (a2_power assert) on the smem
	 * stop request, which makes the kernel queue a crash recovery work
	 * item.  If we boot immediately, that work runs after our start (it
	 * was blocked on rproc->lock while we were stopping), sees the rproc
	 * running and triggers a second, redundant recovery.  Give it time
	 * to run while the state is still OFFLINE (it then skips recovery). */
	usleep(500000);

	if (sysfs_write(g_rproc_path, "start") < 0)
		return;
	if (rproc_wait_state("running", 10000) == 0)
		logmsg("modem restarted (remoteproc running)");
}

/* ---------------- system actions ---------------- */

static void run_system_action(const char *verb)
{
	pid_t pid = fork();

	if (pid == 0) {
		execl("/usr/bin/systemctl", "systemctl", verb, "--no-block",
		      (char *)NULL);
		execl("/bin/systemctl", "systemctl", verb, "--no-block",
		      (char *)NULL);
		_exit(127);
	}
	if (pid < 0)
		logmsg("fork for systemctl %s failed: %s", verb, strerror(errno));
}

/* ---------------- request handling ---------------- */

static void handle_qmi(int fd, const struct sockaddr_qrtr *from,
		       const uint8_t *buf, size_t len)
{
	const struct qmi_hdr *h = (const struct qmi_hdr *)buf;
	const uint8_t *payload;
	size_t plen;
	uint16_t msg_id, txn_id;
	uint32_t client_id = 0;
	bool have_client_id;

	/* QRTR control broadcasts (NEW_SERVER/DEL_SERVER) are delivered to
	 * every local socket; they are not QMI traffic. */
	if (from->sq_port == QRTR_PORT_CTRL)
		return;

	log_hex("rx", buf, len);

	if (len < sizeof(*h)) {
		logmsg("ignoring short packet (%zu bytes) from %u:%u", len,
		       from->sq_node, from->sq_port);
		return;
	}

	if (h->type != QMI_REQUEST) {
		logmsg("ignoring non-request QMI packet type=%u msg=0x%02x from %u:%u",
		       h->type, rd16((const uint8_t *)&h->msg_id),
		       from->sq_node, from->sq_port);
		return;
	}

	msg_id = rd16((const uint8_t *)&h->msg_id);
	txn_id = rd16((const uint8_t *)&h->txn_id);
	payload = buf + sizeof(*h);
	plen = len - sizeof(*h);
	if (rd16((const uint8_t *)&h->msg_len) != plen) {
		logmsg("msg=0x%02x: header msg_len %u != payload %zu, rejecting",
		       msg_id, rd16((const uint8_t *)&h->msg_len), plen);
		qmi_send_resp(fd, from, txn_id, msg_id, QMI_RESULT_FAILURE,
			      QMI_ERR_MALFORMED_MSG);
		return;
	}

	have_client_id = qmi_find_u32(payload, plen, TLV_SS_CLIENT_ID,
				      &client_id) == 0;
	logmsg("request msg=0x%02x txn=%u len=%zu client_id=%s%u from %u:%u",
	       msg_id, txn_id, plen, have_client_id ? "" : "(none) ",
	       client_id, from->sq_node, from->sq_port);

	switch (msg_id) {
	case SSREQ_MSG_SYSTEM_SHUTDOWN:
	case SSREQ_MSG_SYSTEM_RESTART:
		qmi_send_resp(fd, from, txn_id, msg_id, QMI_RESULT_SUCCESS,
			      QMI_ERR_NONE);
		qmi_send_ind(fd, from, msg_id, SSREQ_STATUS_SERVICED);
		logmsg("%s request: executing system %s",
		       msg_id == SSREQ_MSG_SYSTEM_SHUTDOWN ? "shutdown" : "restart",
		       msg_id == SSREQ_MSG_SYSTEM_SHUTDOWN ? g_action_poweroff
							   : g_action_reboot);
		run_system_action(msg_id == SSREQ_MSG_SYSTEM_SHUTDOWN
					  ? g_action_poweroff
					  : g_action_reboot);
		break;

	case SSREQ_MSG_PERIPH_RESTART:
		if (!have_client_id || client_id != SSREQ_CLIENT_MPSS) {
			logmsg("peripheral restart for unsupported client id %u",
			       client_id);
			qmi_send_resp(fd, from, txn_id, msg_id, QMI_RESULT_FAILURE,
				      QMI_ERR_GENERAL);
			break;
		}
		/* Respond and send the SERVICED indication first: the modem
		 * waits at most 1 s for it (SSREQ_REQ_TIMEOUT_MS). */
		qmi_send_resp(fd, from, txn_id, msg_id, QMI_RESULT_SUCCESS,
			      QMI_ERR_NONE);
		qmi_send_ind(fd, from, msg_id, SSREQ_STATUS_SERVICED);
		if (g_dry_run) {
			logmsg("peripheral restart request accepted (dry run, not restarting modem)");
			break;
		}
		logmsg("peripheral restart request accepted, restarting modem");
		usleep(PERIPH_RESTART_DELAY_MS * 1000);
		restart_modem();
		break;

	default:
		logmsg("unsupported message 0x%02x", msg_id);
		qmi_send_resp(fd, from, txn_id, msg_id, QMI_RESULT_FAILURE,
			      QMI_ERR_GENERAL);
		break;
	}
}

static void usage(const char *prog)
{
	fprintf(stderr,
		"Usage: %s [-r <remoteproc-state-path>] [-P <poweroff-cmd>] [-R <reboot-cmd>]\n",
		prog);
}

int main(int argc, char **argv)
{
	struct sockaddr_qrtr addr, from;
	struct pollfd pfd;
	socklen_t alen;
	uint32_t port;
	int fd, opt, rc = 1;
	long since_publish = 0;

	while ((opt = getopt(argc, argv, "hnr:P:R:N:")) != -1) {
		switch (opt) {
		case 'n':
			g_dry_run = true;
			break;
		case 'r':
			g_rproc_path = optarg;
			break;
		case 'N':
			g_rproc_name = optarg;
			break;
		case 'P':
			g_action_poweroff = optarg;
			break;
		case 'R':
			g_action_reboot = optarg;
			break;
		case 'h':
		default:
			usage(argv[0]);
			return opt == 'h' ? 0 : 2;
		}
	}

	signal(SIGCHLD, SIG_IGN);
	struct sigaction sa;

	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_signal;
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);

	fd = socket(AF_QIPCRTR, SOCK_DGRAM | SOCK_CLOEXEC, 0);
	if (fd < 0) {
		logmsg("socket(AF_QIPCRTR) failed: %s", strerror(errno));
		return 1;
	}

	memset(&addr, 0, sizeof(addr));
	addr.sq_family = AF_QIPCRTR;
	addr.sq_node = QRTR_LOCAL_NODE;
	addr.sq_port = 0;
	if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
		logmsg("bind failed: %s", strerror(errno));
		goto out;
	}

	alen = sizeof(addr);
	memset(&addr, 0, sizeof(addr));
	if (getsockname(fd, (struct sockaddr *)&addr, &alen) < 0) {
		logmsg("getsockname failed: %s", strerror(errno));
		goto out;
	}
	port = addr.sq_port;

	if (qrtr_publish(fd, QRTR_LOCAL_NODE, port) < 0)
		goto out;
	logmsg("published SSREQ service id 0x%x instance 0x%x (v%u, qrtr instance 0x%x) at node %u port %u",
	       SSREQ_SERVICE_ID, SSREQ_INSTANCE_APSS, SSREQ_VERSION_MAJOR,
	       SSREQ_QRTR_INSTANCE, QRTR_LOCAL_NODE, port);

	pfd.fd = fd;
	pfd.events = POLLIN;

	while (!g_stop) {
		int pret = poll(&pfd, 1, 1000);

		if (pret < 0) {
			if (errno == EINTR)
				continue;
			logmsg("poll failed: %s", strerror(errno));
			break;
		}
		if (pret == 0) {
			since_publish += 1000;
			if (since_publish >= REPUBLISH_INTERVAL_MS) {
				since_publish = 0;
				qrtr_publish(fd, QRTR_LOCAL_NODE, port);
			}
			continue;
		}
		if (pfd.revents & POLLIN) {
			uint8_t buf[512];
			ssize_t n;
			socklen_t flen = sizeof(from);

			memset(&from, 0, sizeof(from));
			n = recvfrom(fd, buf, sizeof(buf), 0,
				     (struct sockaddr *)&from, &flen);
			if (n < 0) {
				if (errno != EINTR)
					logmsg("recvfrom failed: %s",
					       strerror(errno));
				continue;
			}
			handle_qmi(fd, &from, buf, (size_t)n);
		}
	}

	rc = 0;
out:
	close(fd);
	return rc;
}
