/*
 * net-web - a tiny web UI for /usr/local/bin/net-ctl.sh
 *
 * Single-process, sequential HTTP server (one user is the design limit; the
 * listen backlog queues concurrent browser requests).  Runs as root under
 * systemd so net-ctl.sh is executed directly (no sudo re-exec).
 *
 * Endpoints:
 *   GET  /            the embedded index.html
 *   GET  /api/status   text/plain: `net-ctl.sh status` output (bounded by timeout)
 *   POST /api/run      application/x-www-form-urlencoded: cmd, a1, a2, a3
 *                      starts net-ctl.sh asynchronously, one job at a time
 *   GET  /api/job      JSON: {running, exit, output} of the running/last job
 *
 * Only whitelisted (cmd, args) combinations reach net-ctl.sh, and they are
 * passed via execv argv, never through a shell, so interface names, SSIDs and
 * passwords cannot inject anything.  Binds to the LAN bridge address only
 * (br0): the web UI must not be reachable through the usb-wan or LTE uplink.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
#include <errno.h>
#include <signal.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <netdb.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <ctype.h>

#include "net-web-index.h"   /* generated from index.html at build time */

#define SCRIPT "/usr/local/bin/net-ctl.sh"
#define IFACE   "br0"
#define DIR     "/run/net-web"
#define PORT    80

/* Boundaries: a request bigger than this is bogus, not a UI user. */
#define MAX_REQUEST 16384
#define MAX_BODY    4096
#define MAX_STATUS  65536
#define MAX_JOBLOG  65536
#define STATUS_TIMEOUT_S  20
#define JOB_TIMEOUT_S    240

static int  listen_fd = -1;
static char script_path[256] = SCRIPT;  /* NET_WEB_SCRIPT overrides (tests) */
static char run_dir[256] = DIR;         /* NET_WEB_DIR overrides (tests) */
static char conf_path[256] = "/etc/net-ctl.conf"; /* NET_WEB_CONF (tests) */
static pid_t job_pid = -1;
static int  job_exit = -1;
static char job_started = 0;   /* any job ever started (so /api/job can show it) */

/* ---------------------------------------------------------------- helpers */

static int read_file_limit(const char *path, char *buf, size_t max)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0)
        return -1;
    size_t off = 0;
    while (off + 4096 < max) {
        ssize_t n = read(fd, buf + off, 4096);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            close(fd);
            return -1;
        }
        if (n == 0)
            break;
        off += (size_t)n;
    }
    close(fd);
    buf[off] = '\0';
    return (int)off;
}

/* JSON string escaping into a growable buffer */
struct sbuf { char *p; size_t len, cap; };

static void sbuf_add(struct sbuf *b, const char *s, size_t n)
{
    if (b->len + n + 1 > b->cap) {
        size_t nc = b->cap ? b->cap * 2 : 1024;
        while (nc < b->len + n + 1)
            nc *= 2;
        char *np = realloc(b->p, nc);
        if (!np)
            exit(1);
        b->p = np;
        b->cap = nc;
    }
    memcpy(b->p + b->len, s, n);
    b->len += n;
    b->p[b->len] = '\0';
}

static void json_escape(struct sbuf *b, const char *s)
{
    static const char hex[] = "0123456789abcdef";
    char tmp[8];
    for (; *s; s++) {
        unsigned char c = (unsigned char)*s;
        switch (c) {
        case '"':  sbuf_add(b, "\\\"", 2); break;
        case '\\': sbuf_add(b, "\\\\", 2); break;
        case '\n': sbuf_add(b, "\\n", 2);  break;
        case '\r': sbuf_add(b, "\\r", 2);  break;
        case '\t': sbuf_add(b, "\\t", 2);  break;
        default:
            if (c < 0x20) {
                tmp[0] = '\\'; tmp[1] = 'u'; tmp[2] = '0'; tmp[3] = '0';
                tmp[4] = hex[c >> 4]; tmp[5] = hex[c & 15]; tmp[6] = 0;
                sbuf_add(b, tmp, 6);
            } else {
                sbuf_add(b, s, 1);
            }
        }
    }
}

/* ------------------------------------------------------------------ HTTP */

static void send_all(int fd, const char *buf, size_t len)
{
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, buf + off, len - off, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return;
        }
        off += (size_t)n;
    }
}

static void respond(int fd, int code, const char *ctype,
                    const char *body, size_t blen)
{
    const char *reason =
        code == 200 ? "OK" :
        code == 400 ? "Bad Request" :
        code == 404 ? "Not Found" :
        code == 409 ? "Conflict" :
        code == 500 ? "Internal Server Error" : "Unknown";
    char head[256];
    int hl = snprintf(head, sizeof head,
        "HTTP/1.0 %d %s\r\n"
        "Content-Type: %s\r\n"
        "Content-Length: %zu\r\n"
        "Cache-Control: no-store\r\n"
        "Connection: close\r\n\r\n",
        code, reason, ctype, blen);
    if (hl > 0)
        send_all(fd, head, (size_t)hl);
    if (blen)
        send_all(fd, body, blen);
}

/* Percent-decoding and '+'-to-space for x-www-form-urlencoded values.
 * Returns the malloc'ed decoded string (never NULL, may be empty). */
static char *urldecode(const char *s, size_t n)
{
    char *out = malloc(n + 1);
    if (!out)
        exit(1);
    size_t o = 0;
    for (size_t i = 0; i < n; ) {
        if (s[i] == '+') {
            out[o++] = ' ';
            i++;
        } else if (s[i] == '%' && i + 2 < n &&
                   isxdigit((unsigned char)s[i+1]) &&
                   isxdigit((unsigned char)s[i+2])) {
            char hex[3] = { s[i+1], s[i+2], 0 };
            out[o++] = (char)strtol(hex, NULL, 16);
            i += 3;
        } else {
            out[o++] = s[i++];
        }
    }
    out[o] = '\0';
    return out;
}

/* Parse "k=v&k=v" into a small array.  Pointers are malloc'ed copies. */
#define MAX_FIELDS 8
struct fields { char *k[MAX_FIELDS], *v[MAX_FIELDS]; int n; };

static void parse_fields(struct fields *f, const char *body)
{
    f->n = 0;
    const char *p = body;
    while (f->n < MAX_FIELDS && *p) {
        const char *amp = strchr(p, '&');
        size_t seglen = amp ? (size_t)(amp - p) : strlen(p);
        char *seg = malloc(seglen + 1);
        if (!seg)
            exit(1);
        memcpy(seg, p, seglen);
        seg[seglen] = '\0';
        char *eq = strchr(seg, '=');
        if (eq) {
            *eq = '\0';
            f->k[f->n] = urldecode(seg, strlen(seg));
            f->v[f->n] = urldecode(eq + 1, strlen(eq + 1));
        } else {
            f->k[f->n] = urldecode(seg, strlen(seg));
            f->v[f->n] = strdup("");
            if (!f->v[f->n])
                exit(1);
        }
        free(seg);
        f->n++;
        p = amp ? amp + 1 : p + seglen;
    }
}

static void free_fields(struct fields *f)
{
    for (int i = 0; i < f->n; i++) {
        free(f->k[i]);
        free(f->v[i]);
    }
}

static const char *field(const struct fields *f, const char *key)
{
    for (int i = 0; i < f->n; i++)
        if (strcmp(f->k[i], key) == 0)
            return f->v[i];
    return NULL;
}

/* ------------------------------------------------------------------ jobs */

static void reap_job(void)
{
    if (job_pid > 0) {
        int st;
        pid_t r = waitpid(job_pid, &st, WNOHANG);
        if (r == job_pid) {
            job_exit = WIFEXITED(st) ? WEXITSTATUS(st) : 1;
            job_pid = -1;
        } else if (r < 0) {
            job_pid = -1;
            job_exit = 1;
        }
    }
}

static int job_running(void)
{
    reap_job();
    return job_pid > 0;
}

/* Whitelisting happens here: a1/a2/a3 that pass this check are placed in
 * net-ctl.sh's argv verbatim (execv, no shell). */
static int build_argv(const struct fields *f, const char **argv, int *argc)
{
    const char *cmd = field(f, "cmd");
    const char *a1 = field(f, "a1");
    const char *a2 = field(f, "a2");
    const char *a3 = field(f, "a3");
    if (!cmd)
        return 0;
    if (!a1) a1 = "";
    if (!a2) a2 = "";
    if (!a3) a3 = "";

    if (strcmp(cmd, "wifi") == 0) {
        if (strcmp(a1, "ap") && strcmp(a1, "sta") &&
            strcmp(a1, "ap+sta") && strcmp(a1, "off"))
            return 0;
        argv[0] = "wifi"; argv[1] = a1; *argc = 2;
        return 1;
    }
    if (strcmp(cmd, "usb") == 0) {
        if (strcmp(a1, "lan") && strcmp(a1, "wan"))
            return 0;
        argv[0] = "usb"; argv[1] = a1; *argc = 2;
        return 1;
    }
    if (strcmp(cmd, "lte") == 0) {
        if (strcmp(a1, "on") && strcmp(a1, "off"))
            return 0;
        argv[0] = "lte"; argv[1] = a1; *argc = 2;
        return 1;
    }
    if (strcmp(cmd, "repair") == 0) {
        argv[0] = "repair"; *argc = 1;
        return 1;
    }
    if (strcmp(cmd, "set-apn") == 0) {
        /* empty or "auto" hands the choice back to the network */
        if (strcmp(a1, "auto") == 0)
            a1 = "";
        if (*a1 && (strlen(a1) > 63 || strchr(a1, ' ')))
            return 0;
        argv[0] = "set-apn"; argv[1] = *a1 ? a1 : "auto"; *argc = 2;
        return 1;
    }
    if (strcmp(cmd, "set-ap") == 0) {
        if (!*a1 || strlen(a1) > 32)
            return 0;
        size_t pl = strlen(a2);
        if (pl < 8 || pl > 63)
            return 0;
        argv[0] = "set-ap"; argv[1] = a1; argv[2] = a2; *argc = 3;
        if (*a3) {
            /* a plain channel number only; net-ctl derives hw_mode itself */
            if (strlen(a3) > 3)
                return 0;
            for (const char *p = a3; *p; p++)
                if (!isdigit((unsigned char)*p))
                    return 0;
            int ch = atoi(a3);
            if (ch < 1 || ch > 196)
                return 0;
            argv[3] = a3; *argc = 4;
        }
        return 1;
    }
    if (strcmp(cmd, "set-sta") == 0) {
        if (!*a1 || strlen(a1) > 32)
            return 0;
        size_t pl = strlen(a2);
        if (pl < 8 || pl > 63)
            return 0;
        argv[0] = "set-sta"; argv[1] = a1; argv[2] = a2; *argc = 3;
        return 1;
    }
    return 0;
}

static void api_run(int fd, const char *body)
{
    struct fields f;
    parse_fields(&f, body);

    if (job_running()) {
        free_fields(&f);
        respond(fd, 409, "application/json",
                "{\"running\":true,\"error\":\"a net-ctl action is already running\"}", 60);
        return;
    }

    const char *argv[6] = { NULL, NULL, NULL, NULL, NULL, NULL };
    int argc = 0;
    if (!build_argv(&f, argv, &argc)) {
        free_fields(&f);
        respond(fd, 400, "application/json",
                "{\"error\":\"invalid or unknown command\"}", 37);
        return;
    }

    mkdir(run_dir, 0755);
    pid_t pid = fork();
    if (pid < 0) {
        free_fields(&f);
        respond(fd, 500, "application/json", "{\"error\":\"fork failed\"}", 24);
        return;
    }
    if (pid == 0) {
        /* child: whole output (stdout+stderr) into the job log */
        char logpath[512];
        snprintf(logpath, sizeof logpath, "%s/job.log", run_dir);
        int logfd = open(logpath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (logfd < 0)
            _exit(127);
        dup2(logfd, 1);
        dup2(logfd, 2);
        close(logfd);
        /* the strings in f were malloc'ed and stay valid after exec */
        char *margv[10];
        margv[0] = "timeout";
        char tbuf[8];
        snprintf(tbuf, sizeof tbuf, "%d", JOB_TIMEOUT_S);
        margv[1] = tbuf;
        margv[2] = script_path;
        for (int i = 0; i < argc; i++)
            margv[i + 3] = (char *)argv[i];
        margv[argc + 3] = NULL;
        execv("/usr/bin/timeout", margv);
        /* only reached when the script is missing */
        dprintf(2, "net-web: cannot exec %s: %s\n", SCRIPT, strerror(errno));
        _exit(127);
    }
    job_pid = pid;
    job_exit = -1;
    job_started = 1;
    free_fields(&f);

    char resp[128];
    int n = snprintf(resp, sizeof resp,
        "{\"ok\":true,\"running\":true,\"cmd\":\"%s\"}", argv[0]);
    respond(fd, 200, "application/json", resp, (size_t)n);
}

static void api_job(int fd)
{
    struct sbuf b = { NULL, 0, 0 };
    sbuf_add(&b, "{", 1);
    int running = job_running();
    char tmp[96];
    snprintf(tmp, sizeof tmp, "\"running\":%s,\"exit\":%d,",
             running ? "true" : "false", running ? -1 : job_exit);
    sbuf_add(&b, tmp, strlen(tmp));
    sbuf_add(&b, "\"output\":\"", 10);
    if (job_started) {
        static char logbuf[MAX_JOBLOG];
        char logpath[512];
        snprintf(logpath, sizeof logpath, "%s/job.log", run_dir);
        if (read_file_limit(logpath, logbuf, MAX_JOBLOG - 1) >= 0)
            json_escape(&b, logbuf);
    }
    sbuf_add(&b, "\"}", 2);
    respond(fd, 200, "application/json", b.p ? b.p : "{}", b.len);
    free(b.p);
}

static void api_conf(int fd)
{
    /* /etc/net-ctl.conf is a shell file written by net-ctl.sh save_config.
     * Source it in a shell and print the fields one per line, including the
     * passwords: the UI shows them, and the LAN is the trust boundary here
     * (the same LAN already has ssh with passwordless sudo).  If the file is
     * missing, net-ctl's own defaults apply, so emit exactly those. */
    char cmd[1024];
    snprintf(cmd, sizeof cmd,
        "if [ -f %s ]; then . %s; "
        "else WIFI_MODE=ap; WIFI_SSID=OpenStick; WIFI_PASS=12345678; "
        "WIFI_CHANNEL=6; STA_SSID=Home-WiFi; STA_PASS=HomePassword; "
        "USB_MODE=lan; LTE_MODE=on; MODEM_APN=''; fi; "
        "printf '%%s\\n%%s\\n%%s\\n%%s\\n%%s\\n%%s\\n%%s\\n%%s\\n%%s\\n' "
        "\"$WIFI_MODE\" \"$WIFI_SSID\" \"$WIFI_PASS\" \"$WIFI_CHANNEL\" "
        "\"$STA_SSID\" \"$STA_PASS\" \"$USB_MODE\" \"$LTE_MODE\" \"$MODEM_APN\"",
        conf_path, conf_path);

    static char buf[4096];
    size_t off = 0;
    FILE *pp = popen(cmd, "r");
    if (pp) {
        while (off + 256 < sizeof buf) {
            size_t n = fread(buf + off, 1, 256, pp);
            if (n == 0)
                break;
            off += n;
        }
        pclose(pp);
    }
    buf[off] = '\0';

    /* nine lines: mode, ssid, pass, channel, sta_ssid, sta_pass,
     * usb, lte, apn */
    char *v[9] = { "", "", "", "", "", "", "", "", "" };
    char *p = buf;
    for (int i = 0; i < 9 && p; i++) {
        char *nl = strchr(p, '\n');
        if (nl)
            *nl = '\0';
        v[i] = p;
        /* a value must be single-line: anything else is not a usable SSID */
        p = nl ? nl + 1 : NULL;
    }

    static const char *keys[9] = {
        "wifi_mode", "wifi_ssid", "wifi_pass", "wifi_channel",
        "sta_ssid", "sta_pass", "usb_mode", "lte_mode", "apn"
    };
    struct sbuf b = { NULL, 0, 0 };
    sbuf_add(&b, "{", 1);
    for (int i = 0; i < 9; i++) {
        if (i)
            sbuf_add(&b, ",", 1);
        char kq[32];
        snprintf(kq, sizeof kq, "\"%s\":\"", keys[i]);
        sbuf_add(&b, kq, strlen(kq));
        json_escape(&b, v[i]);
        sbuf_add(&b, "\"", 1);
    }
    sbuf_add(&b, "}", 1);
    respond(fd, 200, "application/json", b.p ? b.p : "{}", b.len);
    free(b.p);
}

static void api_status(int fd)
{
    /* Bounded: a stuck nmcli/mmcli must not wedge the UI forever. */
    char *cmd = NULL;
    if (asprintf(&cmd, "timeout %d %s status 2>&1",
                 STATUS_TIMEOUT_S, script_path) < 0)
        exit(1);
    FILE *pp = popen(cmd, "r");
    free(cmd);
    static char buf[MAX_STATUS];
    size_t off = 0;
    if (pp) {
        while (off + 1024 < sizeof buf) {
            size_t n = fread(buf + off, 1, 1024, pp);
            if (n == 0)
                break;
            off += n;
        }
        int rc = pclose(pp);
        buf[off] = '\0';
        if (rc == 0 && off) {
            respond(fd, 200, "text/plain; charset=utf-8", buf, off);
            return;
        }
        if (off)
            respond(fd, 500, "text/plain; charset=utf-8", buf, off);
        else
            respond(fd, 500, "text/plain; charset=utf-8",
                    "net-ctl.sh status failed\n", 26);
        return;
    }
    respond(fd, 500, "text/plain; charset=utf-8", "popen failed\n", 14);
}

/* ------------------------------------------------------------- requests */

static void handle(int fd)
{
    static char req[MAX_REQUEST];
    size_t have = 0;

    /* 5 s to send the whole request: a client that stalls must not hold up
     * the single-threaded server. */
    struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

    char *hdr_end = NULL;
    while (have < sizeof req - 1) {
        ssize_t n = recv(fd, req + have, sizeof req - 1 - have, 0);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return;                 /* timeout or error: drop the request */
        }
        if (n == 0)
            break;
        have += (size_t)n;
        req[have] = '\0';
        hdr_end = strstr(req, "\r\n\r\n");
        if (hdr_end)
            break;
    }
    if (!hdr_end) {
        respond(fd, 400, "text/plain", "bad request\n", 13);
        return;
    }

    char method[8] = "";
    char path[256] = "";
    if (sscanf(req, "%7s %255s", method, path) != 2) {
        respond(fd, 400, "text/plain", "bad request\n", 13);
        return;
    }

    /* request body (POST forms only, small) */
    size_t body_len = 0;
    char *cl = strcasestr(req, "Content-Length:");
    if (cl)
        body_len = (size_t)strtoul(cl + 15, NULL, 10);
    const char *body = hdr_end + 4;
    size_t body_have = have - (size_t)(body - req);
    if (body_len > MAX_BODY) {
        respond(fd, 400, "text/plain", "body too large\n", 16);
        return;
    }
    while (body_have < body_len && have < sizeof req - 1) {
        ssize_t n = recv(fd, req + have, sizeof req - 1 - have, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR)
                continue;
            break;
        }
        have += (size_t)n;
        req[have] = '\0';
        body_have = have - (size_t)(body - req);
    }
    if (body_have > body_len)
        body_have = body_len;

    /* strip the query string: none of the endpoints use it */
    char *q = strchr(path, '?');
    if (q)
        *q = '\0';

    if (strcmp(method, "GET") == 0) {
        if (strcmp(path, "/") == 0 || strcmp(path, "/index.html") == 0) {
            respond(fd, 200, "text/html; charset=utf-8",
                    INDEX_HTML, sizeof INDEX_HTML - 1);
            return;
        }
        if (strcmp(path, "/api/status") == 0) {
            api_status(fd);
            return;
        }
        if (strcmp(path, "/api/job") == 0) {
            api_job(fd);
            return;
        }
        if (strcmp(path, "/api/conf") == 0) {
            api_conf(fd);
            return;
        }
    } else if (strcmp(method, "POST") == 0 && strcmp(path, "/api/run") == 0) {
        char *b = malloc(body_have + 1);
        if (!b)
            exit(1);
        memcpy(b, body, body_have);
        b[body_have] = '\0';
        api_run(fd, b);
        free(b);
        return;
    }
    respond(fd, 404, "text/plain", "not found\n", 11);
}

/* --------------------------------------------------------------- startup */

static int bind_lan(int port)
{
    /* The web UI must live on the LAN only.  br0 is created by
     * NetworkManager and may not exist yet when this unit starts, so the
     * caller retries. */
    char addr[64] = "";
    const char *env_addr = getenv("NET_WEB_ADDR");
    if (env_addr && *env_addr) {
        snprintf(addr, sizeof addr, "%s", env_addr);
    } else {
        struct ifaddrs *ifa = NULL;
        if (getifaddrs(&ifa) != 0)
            return -1;
        for (struct ifaddrs *i = ifa; i; i = i->ifa_next) {
            if (i->ifa_addr && i->ifa_addr->sa_family == AF_INET &&
                strcmp(i->ifa_name, IFACE) == 0) {
                struct sockaddr_in *sin = (struct sockaddr_in *)i->ifa_addr;
                if (inet_ntop(AF_INET, &sin->sin_addr, addr, sizeof addr))
                    break;
                addr[0] = '\0';
            }
        }
        freeifaddrs(ifa);
        if (!addr[0]) {
            errno = ENOENT;
            return -1;
        }
    }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0)
        return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in sa = { 0 };
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, addr, &sa.sin_addr) != 1) {
        close(fd);
        errno = EINVAL;
        return -1;
    }
    if (bind(fd, (struct sockaddr *)&sa, sizeof sa) < 0) {
        int e = errno;
        close(fd);
        errno = e;
        return -1;
    }
    if (listen(fd, 16) < 0) {
        int e = errno;
        close(fd);
        errno = e;
        return -1;
    }
    listen_fd = fd;
    return 0;
}

int main(void)
{
    signal(SIGCHLD, SIG_DFL);
    signal(SIGPIPE, SIG_IGN);
    mkdir(run_dir, 0755);
    {
        const char *s = getenv("NET_WEB_SCRIPT");
        if (s && *s)
            snprintf(script_path, sizeof script_path, "%s", s);
        s = getenv("NET_WEB_DIR");
        if (s && *s)
            snprintf(run_dir, sizeof run_dir, "%s", s);
        s = getenv("NET_WEB_CONF");
        if (s && *s)
            snprintf(conf_path, sizeof conf_path, "%s", s);
    }

    /* br0 appears when NetworkManager activates lan-bridge; wait for it */
    int port = PORT;
    const char *env_port = getenv("NET_WEB_PORT");
    if (env_port && atoi(env_port) > 0)
        port = atoi(env_port);
    for (int i = 0; ; i++) {
        if (bind_lan(port) == 0)
            break;
        if (i >= 90) {   /* ~3 minutes, then let systemd restart the unit */
            fprintf(stderr, "net-web: cannot bind to %s:%d: %s\n",
                    IFACE, port, strerror(errno));
            return 1;
        }
        sleep(2);
    }

    for (;;) {
        int fd = accept(listen_fd, NULL, NULL);
        if (fd < 0) {
            if (errno == EINTR)
                continue;
            sleep(1);
            continue;
        }
        handle(fd);
        close(fd);
        reap_job();
    }
}
