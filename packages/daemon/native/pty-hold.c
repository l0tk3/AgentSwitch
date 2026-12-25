/* pty-hold: holds one terminal's pseudo-terminal and its program so that they outlive the service
 * (docs/terminal-v0.md §10). One process per terminal, like dtach or abduco: it starts the program on a pty, keeps the
 * pty's output in a ring buffer with a byte offset, and serves one client — the daemon — on a Unix socket. When the
 * daemon goes (a restart, an update), the program and this process go on; the next daemon connects, says where it
 * stopped reading, and is sent the rest. macOS and Linux, the same source.
 *
 *   pty-hold <socket>        the spec on stdin (below); prints "ready <pid>\n" or "error <why>\n" on stdout, then
 *                            leaves stdin, stdout and stderr for /dev/null and runs until the program has ended and
 *                            the daemon has collected that (or nobody came for a day)
 *
 * The spec, fields ended by NUL: "agentswitch-pty-hold 1", token, cols, rows, ring bytes, cwd, file, argc, argv…,
 * envc, env… (`NAME=value`). On stdin and not on the command line: the environment carries the terminal's hook token.
 *
 * Wire: frames of a type byte, a 4-byte big-endian length and the payload.
 *   daemon → hold   HELLO   u16 version, u64 offset to send from, the token
 *                   INPUT   bytes for the program
 *                   RESIZE  u16 cols, u16 rows
 *                   SIGNAL  i32 signal, to the program's process group
 *                   COLLECT the program's end is taken note of: exit
 *   hold → daemon   WELCOME u16 version, i32 pid, u16 cols, u16 rows, u64 first offset kept, u64 next offset,
 *                           u8 ended, i32 exit code, i32 signal
 *                   DATA    u64 offset, bytes
 *                   EXIT    i32 exit code, i32 signal
 *                   ERROR   a sentence, then the connection closes
 * Versions only grow: a frame type is never given another meaning. A newer client connecting gets the older version
 * in WELCOME and speaks that. A connection takes the client's place only once its token is right: the daemon connected
 * is not cut off by one that does not know it. */

#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#include <mach-o/dyld.h>
#include <util.h>
#else
#define _GNU_SOURCE
#include <pty.h>
#endif
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifndef PATH_MAX
#define PATH_MAX 4096
#endif

#define VERSION 1
#define MAGIC "agentswitch-pty-hold 1"
#define MAX_SPEC (4 << 20)
#define MAX_FRAME (1 << 20)
#define SEND_CHUNK (64 << 10)
#define HELLO_MS 5000
#define LINGER_S (24 * 3600)

enum { HELLO = 1, INPUT = 2, RESIZE = 3, SIGNAL = 4, COLLECT = 5, WELCOME = 0x81, DATA = 0x82, EXIT = 0x83, ERROR = 0x84 };

static char *sock_path;
static int listen_fd = -1, master = -1;
static pid_t child = -1;
static int ended = 0, exit_code = 0, exit_signal = 0;
static unsigned short cols = 120, rows = 36;
static char *token;

/* Output: the last `cap` bytes, at absolute offsets [end - kept, end). */
static unsigned char *ring;
static size_t cap, kept;
static uint64_t end_off;

/* Input waiting for the pty to take it. */
static unsigned char *inq;
static size_t inq_len, inq_cap;

/* The one client, and one that has connected and not yet said its token: it takes the client's place only once it has
 * (a wrong token never cuts the daemon off). */
static int client = -1, authed = 0;
static int pend = -1;
static long long pend_since;
static unsigned char pend_in[5 + 2 + 8 + 512]; static size_t pend_len;
static unsigned char *cin; static size_t cin_len;              /* frames read so far */
static unsigned char *cout; static size_t cout_len, cout_off;  /* a frame being written */
static uint64_t cursor;                                         /* next offset to send */
static int exit_told = 0;

static long long now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void put16(unsigned char *p, unsigned v) { p[0] = v >> 8; p[1] = v; }
static void put32(unsigned char *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }
static void put64(unsigned char *p, uint64_t v) { put32(p, (uint32_t)(v >> 32)); put32(p + 4, (uint32_t)v); }
static unsigned get16(const unsigned char *p) { return (unsigned)p[0] << 8 | p[1]; }
static uint32_t get32(const unsigned char *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
static uint64_t get64(const unsigned char *p) { return (uint64_t)get32(p) << 32 | get32(p + 4); }

static void nonblock(int fd) { fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK); }
static void cloexec(int fd) { fcntl(fd, F_SETFD, FD_CLOEXEC); }

static void drop_client(void) {
  if (client >= 0) close(client);
  client = -1; authed = 0; cin_len = 0; cout_len = cout_off = 0; exit_told = 0;
}

static void finish(int code) {
  if (sock_path) unlink(sock_path);
  _exit(code);
}

/* A frame queued for the client: only one at a time, the next made when this one is written. */
static void frame(int type, const unsigned char *a, size_t alen, const unsigned char *b, size_t blen) {
  size_t n = 5 + alen + blen;
  unsigned char *f = realloc(cout, n);
  if (!f) { drop_client(); return; }
  cout = f;
  f[0] = (unsigned char)type;
  put32(f + 1, (uint32_t)(alen + blen));
  if (alen) memcpy(f + 5, a, alen);
  if (blen) memcpy(f + 5 + alen, b, blen);
  cout_len = n; cout_off = 0;
}

static void drop_pend(void) {
  if (pend >= 0) close(pend);
  pend = -1; pend_len = 0;
}

/* A refusal to the connection that has not said its token: one short frame, best effort, then it is closed. */
static void refuse_pend(const char *why) {
  unsigned char f[5 + 200];
  size_t n = strlen(why) > 200 ? 200 : strlen(why);
  f[0] = ERROR; put32(f + 1, (uint32_t)n); memcpy(f + 5, why, n);
  (void)!write(pend, f, 5 + n);
  drop_pend();
}

static void error_and_close(const char *why) {
  frame(ERROR, (const unsigned char *)why, strlen(why), NULL, 0);
  /* Best effort: blocking for this one short frame. */
  int fl = fcntl(client, F_GETFL);
  fcntl(client, F_SETFL, fl & ~O_NONBLOCK);
  (void)!write(client, cout, cout_len);
  drop_client();
}

static uint64_t first_kept(void) { return end_off - kept; }

/* The next DATA frame from the ring, from `cursor` (moved up past what is no longer kept). */
static void next_data(void) {
  if (cursor < first_kept()) cursor = first_kept();
  if (cursor >= end_off) return;
  size_t n = (size_t)(end_off - cursor);
  if (n > SEND_CHUNK) n = SEND_CHUNK;
  /* The ring as two runs at most. */
  size_t start = (size_t)(cursor % cap), first = n < cap - start ? n : cap - start;
  unsigned char head[8];
  put64(head, cursor);
  unsigned char *tmp = malloc(n);
  if (!tmp) return;
  memcpy(tmp, ring + start, first);
  if (first < n) memcpy(tmp + first, ring, n - first);
  frame(DATA, head, 8, tmp, n);
  free(tmp);
  cursor += n;
}

static void exit_frame(void) {
  unsigned char p[8];
  put32(p, (uint32_t)exit_code); put32(p + 4, (uint32_t)exit_signal);
  frame(EXIT, p, 8, NULL, 0);
  exit_told = 1;
}

/* Something to write: the frame in hand, else data, else the program's end once all data is out. */
static int want_write(void) {
  if (client < 0 || !authed) return 0;
  if (cout_off < cout_len) return 1;
  cout_len = cout_off = 0;
  if (cursor < end_off) { next_data(); return cout_len > 0; }
  if (ended && !exit_told) { exit_frame(); return 1; }
  return 0;
}

static void flush_client(void) {
  while (client >= 0 && want_write()) {
    ssize_t w = write(client, cout + cout_off, cout_len - cout_off);
    if (w < 0) { if (errno == EAGAIN || errno == EINTR) return; drop_client(); return; }
    cout_off += (size_t)w;
  }
}

static void keep_output(const unsigned char *b, size_t n) {
  for (size_t i = 0; i < n;) {
    size_t at = (size_t)(end_off % cap), run = cap - at < n - i ? cap - at : n - i;
    memcpy(ring + at, b + i, run);
    i += run; end_off += run;
  }
  kept = kept + n > cap ? cap : kept + n;
}

static void read_pty(void) {
  unsigned char buf[16384];
  for (;;) {
    ssize_t r = read(master, buf, sizeof buf);
    if (r > 0) { keep_output(buf, (size_t)r); continue; }
    if (r < 0 && (errno == EAGAIN || errno == EINTR)) return;
    /* EIO (no one has the other end open any more) or EOF. */
    close(master); master = -1;
    return;
  }
}

static void write_pty(void) {
  while (master >= 0 && inq_len) {
    ssize_t w = write(master, inq, inq_len);
    if (w < 0) { if (errno == EAGAIN || errno == EINTR) return; inq_len = 0; return; }
    memmove(inq, inq + w, inq_len - (size_t)w);
    inq_len -= (size_t)w;
  }
}

static void queue_input(const unsigned char *b, size_t n) {
  if (master < 0 || ended) return;
  if (inq_len + n > inq_cap) {
    size_t want = inq_len + n > 2 * inq_cap ? inq_len + n : 2 * inq_cap;
    if (want > (8u << 20)) return;   /* nobody types 8 MB ahead of the program */
    unsigned char *q = realloc(inq, want);
    if (!q) return;
    inq = q; inq_cap = want;
  }
  memcpy(inq + inq_len, b, n);
  inq_len += n;
  write_pty();
}

static void reap(void) {
  if (ended || child < 0) return;
  int status;
  pid_t r = waitpid(child, &status, WNOHANG);
  if (r != child) return;
  ended = 1;
  if (WIFEXITED(status)) exit_code = WEXITSTATUS(status);
  else if (WIFSIGNALED(status)) { exit_signal = WTERMSIG(status); exit_code = 128 + exit_signal; }
  /* What the program wrote last is still in the pty. */
  if (master >= 0) read_pty();
}

static int same(const unsigned char *a, size_t alen, const char *b) {
  size_t blen = strlen(b);
  unsigned char d = alen != blen;
  for (size_t i = 0; i < alen && i < blen; i++) d |= a[i] ^ (unsigned char)b[i];
  return d == 0;
}

/* The client a newer connection takes the place of is told so, when no frame to it is half written (then it could not
 * tell the notice from the frame): a daemon still there does not take the connection's end for the program's. */
static void tell_replaced(void) {
  static const char why[] = "replaced: a newer connection has this terminal";
  unsigned char f[5 + sizeof why - 1];
  if (client < 0 || !authed || cout_off != cout_len) return;
  f[0] = ERROR; put32(f + 1, (uint32_t)(sizeof why - 1)); memcpy(f + 5, why, sizeof why - 1);
  (void)!write(client, f, sizeof f);   /* best effort, without blocking: a daemon gone hears nothing */
}

/* The waiting connection's HELLO: right, and it becomes the client (the older one, a daemon gone or going, is let go). */
static void on_hello(int type, const unsigned char *p, size_t n) {
  if (type != HELLO || n < 10) { refuse_pend("hello first"); return; }
  unsigned version = get16(p);
  if (version < 1) { refuse_pend("this holder speaks version 1 and up"); return; }
  if (!same(p + 10, n - 10, token)) { refuse_pend("wrong token"); return; }
  tell_replaced();
  drop_client();
  client = pend; pend = -1; pend_len = 0;
  authed = 1;
  {
    cursor = get64(p + 2);
    if (cursor > end_off) cursor = end_off;   /* "from the end" asked with any large offset */
    unsigned char w[2 + 4 + 2 + 2 + 8 + 8 + 1 + 4 + 4];
    put16(w, version < VERSION ? version : VERSION);
    put32(w + 2, (uint32_t)child);
    put16(w + 6, cols); put16(w + 8, rows);
    put64(w + 10, first_kept()); put64(w + 18, end_off);
    w[26] = (unsigned char)ended;
    put32(w + 27, (uint32_t)exit_code); put32(w + 31, (uint32_t)exit_signal);
    frame(WELCOME, w, sizeof w, NULL, 0);
  }
}

static void on_frame(int type, const unsigned char *p, size_t n) {
  switch (type) {
    case INPUT: queue_input(p, n); break;
    case RESIZE:
      if (n >= 4) {
        cols = (unsigned short)get16(p); rows = (unsigned short)get16(p + 2);
        struct winsize ws = { .ws_row = rows, .ws_col = cols };
        if (master >= 0) ioctl(master, TIOCSWINSZ, &ws);
      }
      break;
    case SIGNAL:
      if (n >= 4 && !ended) {
        int sig = (int)get32(p);
        if (kill(-child, sig) < 0) kill(child, sig);
      }
      break;
    case COLLECT:
      if (ended) finish(0);
      break;
    default: break;   /* a newer client's frame this version does not know */
  }
}

static void read_client(void) {
  unsigned char buf[16384];
  ssize_t r = read(client, buf, sizeof buf);
  if (r == 0 || (r < 0 && errno != EAGAIN && errno != EINTR)) { drop_client(); return; }
  if (r < 0) return;
  unsigned char *b = realloc(cin, cin_len + (size_t)r);
  if (!b) { drop_client(); return; }
  cin = b;
  memcpy(cin + cin_len, buf, (size_t)r);
  cin_len += (size_t)r;
  size_t at = 0;
  while (client >= 0 && cin_len - at >= 5) {
    uint32_t n = get32(cin + at + 1);
    if (n > MAX_FRAME) { error_and_close("frame too large"); return; }
    if (cin_len - at < 5 + n) break;
    on_frame(cin[at], cin + at + 5, n);
    at += 5 + n;
  }
  if (client >= 0) { memmove(cin, cin + at, cin_len - at); cin_len -= at; }
}

static void read_pend(void) {
  ssize_t r = read(pend, pend_in + pend_len, sizeof pend_in - pend_len);
  if (r == 0 || (r < 0 && errno != EAGAIN && errno != EINTR)) { drop_pend(); return; }
  if (r < 0) return;
  pend_len += (size_t)r;
  if (pend_len < 5) return;
  uint32_t n = get32(pend_in + 1);
  if (n > sizeof pend_in - 5) { refuse_pend("hello too large"); return; }
  if (pend_len < 5 + n) return;
  /* Nothing comes after HELLO before WELCOME: anything more was sent early and is dropped with the buffer. */
  on_hello(pend_in[0], pend_in + 5, n);
}

static void accept_client(void) {
  int fd = accept(listen_fd, NULL, NULL);
  if (fd < 0) return;
  /* One waiting connection at a time: a newer one takes the older one's place in the queue, not the client's. */
  drop_pend();
  nonblock(fd); cloexec(fd);
  pend = fd; pend_len = 0; pend_since = now_ms();
}

/* Spec reading. */
static char *spec; static size_t spec_len, spec_at;
static const char *field(void) {
  if (spec_at >= spec_len) return NULL;
  const char *f = spec + spec_at;
  const char *nul = memchr(f, 0, spec_len - spec_at);
  if (!nul) return NULL;
  spec_at = (size_t)(nul - spec) + 1;
  return f;
}

static void say(const char *line) { (void)!write(1, line, strlen(line)); }
static void fail(const char *why) { char b[512]; snprintf(b, sizeof b, "error %s\n", why); say(b); exit(1); }

/* execvp with the program's own PATH, not this process's. */
static void exec_with_path(const char *file, char *const argv[], char *const envp[]) {
  if (strchr(file, '/')) { execve(file, argv, envp); return; }
  const char *path = "/usr/bin:/bin";
  for (char *const *e = envp; *e; e++) if (strncmp(*e, "PATH=", 5) == 0) path = *e + 5;
  char buf[4096];
  int saved = ENOENT;
  while (*path) {
    const char *colon = strchr(path, ':');
    size_t len = colon ? (size_t)(colon - path) : strlen(path);
    if (len && len + strlen(file) + 2 < sizeof buf) {
      memcpy(buf, path, len); buf[len] = '/'; strcpy(buf + len + 1, file);
      execve(buf, argv, envp);
      if (errno != ENOENT && errno != ENOTDIR) saved = errno;
    }
    path += len + (colon ? 1 : 0);
  }
  errno = saved;
}

/* ---- spawner mode (`pty-hold --spawner <socket> <token_file>`, #5471)
 * Runs under launchd on macOS outside AgentSwitch.app's Mach coalition so updating or quitting the app never leaves a
 * macOS 27 "Running in Background" ghost Dock icon whose termination kills kept sessions. Each authenticated request
 * double-forks this same binary as `pty-hold <hold_sock>` so holders inherit launchd's coalition and survive restarts
 * of both AgentSwitch.app and the spawner itself. */

static volatile sig_atomic_t spawner_stop = 0;
static void on_spawner_term(int sig) { (void)sig; spawner_stop = 1; }

static int resolve_self_exe(const char *argv0, char *out, size_t out_sz) {
  char raw[PATH_MAX];
#if defined(__APPLE__)
  uint32_t sz = (uint32_t)sizeof raw;
  if (_NSGetExecutablePath(raw, &sz) == 0 && realpath(raw, out) != NULL) return 0;
#else
  ssize_t n = readlink("/proc/self/exe", raw, sizeof raw - 1);
  if (n > 0) {
    raw[n] = '\0';
    if (realpath(raw, out) != NULL) return 0;
  }
#endif
  if (argv0 && realpath(argv0, out) != NULL) return 0;
  if (argv0 && strlen(argv0) < out_sz) { strcpy(out, argv0); return 0; }
  return -1;
}

static int read_spawner_token(const char *path, char *out, size_t out_sz) {
  int fd = open(path, O_RDONLY | O_NOFOLLOW);
  if (fd < 0) return -1;
  struct stat st;
  if (fstat(fd, &st) < 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid()) { close(fd); return -1; }
  size_t len = 0;
  for (;;) {
    ssize_t r = read(fd, out + len, out_sz - 1 - len);
    if (r < 0) { if (errno == EINTR) continue; close(fd); return -1; }
    if (r == 0) break;
    len += (size_t)r;
    if (len >= out_sz - 1) { close(fd); return -1; }
  }
  close(fd);
  while (len > 0 && (out[len - 1] == '\n' || out[len - 1] == '\r')) len--;
  out[len] = '\0';
  if (len == 0 || memchr(out, '\0', len) != NULL) return -1;
  return 0;
}

static int peer_same_uid(int fd) {
#if defined(__APPLE__)
  uid_t euid = (uid_t)-1;
  gid_t egid = (gid_t)-1;
  return getpeereid(fd, &euid, &egid) == 0 && euid == geteuid();
#elif defined(SO_PEERCRED)
  struct ucred cr;
  socklen_t len = sizeof cr;
  return getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cr, &len) == 0 && cr.uid == geteuid();
#else
  (void)fd;
  return 1;
#endif
}

static int read_exact_deadline(int fd, unsigned char *dst, size_t n, long long deadline) {
  size_t got = 0;
  while (got < n) {
    long long rem = deadline - now_ms();
    if (rem <= 0) return -1;
    struct pollfd p = { .fd = fd, .events = POLLIN };
    int pr = poll(&p, 1, (int)(rem > 1000 ? 1000 : rem));
    if (pr < 0) { if (errno == EINTR) { if (spawner_stop) return -1; continue; } return -1; }
    if (pr == 0) continue;
    ssize_t r = read(fd, dst + got, n - got);
    if (r < 0) { if (errno == EINTR || errno == EAGAIN) continue; return -1; }
    if (r == 0) return -1;
    got += (size_t)r;
  }
  return 0;
}

static void write_reply_line(int fd, const char *line) {
  size_t len = strlen(line), off = 0;
  long long deadline = now_ms() + 2000;
  while (off < len) {
    long long rem = deadline - now_ms();
    if (rem <= 0) return;
    struct pollfd p = { .fd = fd, .events = POLLOUT };
    int pr = poll(&p, 1, (int)rem);
    if (pr <= 0) { if (pr < 0 && errno == EINTR) continue; return; }
    ssize_t w = write(fd, line + off, len - off);
    if (w < 0) { if (errno == EINTR || errno == EAGAIN) continue; return; }
    off += (size_t)w;
  }
}

static int probe_fda(void) {
#if defined(__APPLE__)
  int fd = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY | O_CLOEXEC);
  if (fd >= 0) {
    close(fd);
    return 1;
  }
  return 0;
#else
  return -1;
#endif
}

static const char *fda_reply_line(int r) {
  if (r > 0) return "fda granted\n";
  if (r == 0) return "fda denied\n";
  return "fda unsupported\n";
}

static const char *folder_subdir(const char *name) {
  if (strcmp(name, "desktop") == 0) return "Desktop";
  if (strcmp(name, "documents") == 0) return "Documents";
  if (strcmp(name, "downloads") == 0) return "Downloads";
  return NULL;
}

static int probe_folder(const char *name) {
  const char *sub = folder_subdir(name);
  if (!sub) return -2;
#if defined(__APPLE__)
  const char *home = getenv("HOME");
  if (!home || home[0] != '/') {
    struct passwd *pw = getpwuid(geteuid());
    home = pw ? pw->pw_dir : NULL;
  }
  if (!home || home[0] != '/') return 0;
  char path[PATH_MAX];
  int n = snprintf(path, sizeof path, "%s/%s", home, sub);
  if (n < 0 || (size_t)n >= sizeof path) return 0;
  DIR *d = opendir(path);
  if (d) {
    closedir(d);
    return 1;
  }
  return 0;
#else
  (void)sub;
  return -1;
#endif
}

static const char *folder_reply_line(int r) {
  if (r > 0) return "folder granted\n";
  if (r == 0) return "folder denied\n";
  return "folder unsupported\n";
}

static void handle_spawner_client(int fd, int listen_fd_spawner, const char *self_exe, const char *spawner_token) {
  if (!peer_same_uid(fd)) { write_reply_line(fd, "error wrong user\n"); return; }
  nonblock(fd);
  long long req_deadline = now_ms() + 5000;
  unsigned char hdr[4];
  if (read_exact_deadline(fd, hdr, sizeof hdr, req_deadline) < 0) { write_reply_line(fd, "error bad request\n"); return; }
  uint32_t payload_len = get32(hdr);
  if (payload_len < 4 || payload_len > MAX_SPEC + 512) { write_reply_line(fd, "error request too large\n"); return; }
  unsigned char *buf = malloc(payload_len);
  if (!buf) { write_reply_line(fd, "error out of memory\n"); return; }
  if (read_exact_deadline(fd, buf, payload_len, req_deadline) < 0) {
    free(buf);
    write_reply_line(fd, "error request truncated\n");
    return;
  }
  /* Wire:
   *   spawn:        <token>\0<hold_sock>\0<spec_bytes...>   (hold_sock starts with '/')
   *   probe-folder: <token>\0probe-folder:<name>\0          (name in {desktop,documents,downloads}, no trailing bytes)
   *   probe-fda:    <token>\0probe-fda\0                    (no trailing bytes; legacy) */
  unsigned char *nul1 = memchr(buf, 0, payload_len);
  if (!nul1) { free(buf); write_reply_line(fd, "error bad request\n"); return; }
  size_t tok_len = (size_t)(nul1 - buf);
  if (!same(buf, tok_len, spawner_token)) { free(buf); write_reply_line(fd, "error bad token\n"); return; }
  unsigned char *sock_ptr = nul1 + 1;
  size_t after_tok = payload_len - (tok_len + 1);
  unsigned char *nul2 = memchr(sock_ptr, 0, after_tok);
  if (!nul2) { free(buf); write_reply_line(fd, "error bad request\n"); return; }
  size_t sock_len = (size_t)(nul2 - sock_ptr);
  unsigned char *spec_ptr = nul2 + 1;
  size_t spec_n = payload_len - (size_t)(spec_ptr - buf);
  if (sock_len == 9 && memcmp(sock_ptr, "probe-fda", 9) == 0) {
    free(buf);
    if (spec_n != 0) { write_reply_line(fd, "error bad request\n"); return; }
    write_reply_line(fd, fda_reply_line(probe_fda()));
    return;
  }
  if (sock_len >= 13 && memcmp(sock_ptr, "probe-folder:", 13) == 0) {
    size_t flen = sock_len - 13;
    char fname[32];
    if (spec_n != 0 || flen >= sizeof fname) {
      free(buf);
      write_reply_line(fd, "error bad request\n");
      return;
    }
    memcpy(fname, sock_ptr + 13, flen);
    fname[flen] = '\0';
    free(buf);
    if (!folder_subdir(fname)) {
      write_reply_line(fd, "error bad folder\n");
      return;
    }
    /* Double-fork worker so opendir() blocking on a macOS TCC consent dialog never stalls the spawner accept loop. */
    pid_t p1 = fork();
    if (p1 < 0) { write_reply_line(fd, "error fork failed\n"); return; }
    if (p1 == 0) {
      pid_t p2 = fork();
      if (p2 == 0) {
        close(listen_fd_spawner);
        signal(SIGTERM, SIG_DFL);
        signal(SIGINT, SIG_DFL);
        signal(SIGHUP, SIG_DFL);
        signal(SIGPIPE, SIG_IGN);
        int r = probe_folder(fname);
        write_reply_line(fd, folder_reply_line(r));
        close(fd);
        _exit(0);
      }
      _exit(p2 < 0 ? 1 : 0);
    }
    while (waitpid(p1, NULL, 0) < 0 && errno == EINTR) {}
    return;
  }
  struct sockaddr_un check_un;
  if (sock_len == 0 || sock_len >= sizeof check_un.sun_path || sock_ptr[0] != '/' ||
      memchr(sock_ptr, '\n', sock_len) != NULL || memchr(sock_ptr, '\r', sock_len) != NULL) {
    free(buf);
    write_reply_line(fd, "error bad socket path\n");
    return;
  }
  char hold_sock[sizeof check_un.sun_path];
  memcpy(hold_sock, sock_ptr, sock_len);
  hold_sock[sock_len] = '\0';
  if (spec_n == 0 || spec_n > MAX_SPEC) { free(buf); write_reply_line(fd, "error bad spec\n"); return; }

  int in_pipe[2] = { -1, -1 }, out_pipe[2] = { -1, -1 };
  if (pipe(in_pipe) < 0 || pipe(out_pipe) < 0) {
    if (in_pipe[0] >= 0) { close(in_pipe[0]); close(in_pipe[1]); }
    free(buf);
    write_reply_line(fd, "error no pipe\n");
    return;
  }
  cloexec(in_pipe[0]); cloexec(in_pipe[1]);
  cloexec(out_pipe[0]); cloexec(out_pipe[1]);

  pid_t p1 = fork();
  if (p1 < 0) {
    close(in_pipe[0]); close(in_pipe[1]); close(out_pipe[0]); close(out_pipe[1]);
    free(buf);
    write_reply_line(fd, "error fork failed\n");
    return;
  }
  if (p1 == 0) {
    pid_t p2 = fork();
    if (p2 == 0) {
      if (dup2(in_pipe[0], 0) < 0 || dup2(out_pipe[1], 1) < 0) _exit(127);
      int dn = open("/dev/null", O_RDWR);
      if (dn >= 0) { dup2(dn, 2); if (dn > 2) close(dn); }
      (void)setsid();
      signal(SIGTERM, SIG_DFL);
      signal(SIGINT, SIG_DFL);
      signal(SIGHUP, SIG_DFL);
      signal(SIGPIPE, SIG_DFL);
      execl(self_exe, self_exe, hold_sock, (char *)NULL);
      const char *msg = "error cannot exec pty-hold\n";
      (void)!write(1, msg, strlen(msg));
      _exit(127);
    }
    _exit(p2 < 0 ? 1 : 0);
  }
  close(in_pipe[0]);
  close(out_pipe[1]);
  while (waitpid(p1, NULL, 0) < 0 && errno == EINTR) {}

  int in_fd = in_pipe[1], out_fd = out_pipe[0];
  nonblock(in_fd);
  nonblock(out_fd);
  size_t in_off = 0, out_len = 0;
  char reply[512];
  long long spawn_deadline = now_ms() + 10000;
  int have_line = 0;
  while (out_fd >= 0 && !have_line) {
    long long rem = spawn_deadline - now_ms();
    if (rem <= 0) break;
    struct pollfd pfds[2];
    int nf = 0, i_in = -1, i_out = -1;
    if (in_fd >= 0) { pfds[nf] = (struct pollfd){ .fd = in_fd, .events = POLLOUT }; i_in = nf++; }
    pfds[nf] = (struct pollfd){ .fd = out_fd, .events = POLLIN }; i_out = nf++;
    int pr = poll(pfds, (nfds_t)nf, (int)(rem > 500 ? 500 : rem));
    if (pr < 0) { if (errno == EINTR) continue; break; }
    if (pr == 0) continue;
    if (i_in >= 0 && (pfds[i_in].revents & (POLLOUT | POLLERR | POLLHUP))) {
      ssize_t w = write(in_fd, spec_ptr + in_off, spec_n - in_off);
      if (w > 0) {
        in_off += (size_t)w;
        if (in_off >= spec_n) { close(in_fd); in_fd = -1; }
      } else if (w < 0 && errno != EAGAIN && errno != EINTR) {
        close(in_fd); in_fd = -1;
      }
    }
    if (pfds[i_out].revents & (POLLIN | POLLHUP | POLLERR)) {
      ssize_t r = read(out_fd, reply + out_len, sizeof reply - 1 - out_len);
      if (r > 0) {
        out_len += (size_t)r;
        reply[out_len] = '\0';
        char *nl = memchr(reply, '\n', out_len);
        if (nl) { nl[1] = '\0'; have_line = 1; break; }
        if (out_len >= sizeof reply - 1) { reply[sizeof reply - 2] = '\n'; reply[sizeof reply - 1] = '\0'; have_line = 1; break; }
      } else if (r == 0 || (r < 0 && errno != EAGAIN && errno != EINTR)) {
        close(out_fd); out_fd = -1;
      }
    }
  }
  if (in_fd >= 0) close(in_fd);
  if (out_fd >= 0) close(out_fd);
  free(buf);
  write_reply_line(fd, have_line ? reply : "error holder did not answer\n");
}

static int run_spawner(const char *argv0, const char *spawner_sock, const char *token_path) {
  /* Ensure stdio fds 0..2 are occupied so listen/client/pipe fds are always >= 3 (safe for dup2 in child). */
  for (int fd = 0; fd <= 2; fd++) {
    if (fcntl(fd, F_GETFD) < 0 && errno == EBADF) {
      int dn = open("/dev/null", O_RDWR);
      if (dn >= 0 && dn != fd) { dup2(dn, fd); close(dn); }
    }
  }
  signal(SIGHUP, SIG_IGN);
  signal(SIGPIPE, SIG_IGN);
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_handler = on_spawner_term;
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGINT, &sa, NULL);

  char self_exe[PATH_MAX];
  if (resolve_self_exe(argv0, self_exe, sizeof self_exe) < 0) {
    fprintf(stderr, "pty-hold --spawner: cannot resolve own executable\n");
    return 1;
  }
  char spawner_token[257];
  if (read_spawner_token(token_path, spawner_token, sizeof spawner_token) < 0) {
    fprintf(stderr, "pty-hold --spawner: cannot read token file %s\n", token_path);
    return 1;
  }
  struct sockaddr_un addr;
  memset(&addr, 0, sizeof addr);
  addr.sun_family = AF_UNIX;
  if (strlen(spawner_sock) >= sizeof addr.sun_path) {
    fprintf(stderr, "pty-hold --spawner: socket path too long\n");
    return 1;
  }
  strcpy(addr.sun_path, spawner_sock);
  int probe = socket(AF_UNIX, SOCK_STREAM, 0);
  if (probe >= 0 && connect(probe, (struct sockaddr *)&addr, sizeof addr) == 0) {
    close(probe);
    fprintf(stderr, "pty-hold --spawner: another spawner is already listening on %s\n", spawner_sock);
    return 1;
  }
  if (probe >= 0) close(probe);
  unlink(spawner_sock);
  int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (lfd < 0) { fprintf(stderr, "pty-hold --spawner: socket failed\n"); return 1; }
  mode_t old = umask(077);
  if (bind(lfd, (struct sockaddr *)&addr, sizeof addr) < 0) {
    umask(old); close(lfd);
    fprintf(stderr, "pty-hold --spawner: bind failed: %s\n", strerror(errno));
    return 1;
  }
  umask(old);
  chmod(spawner_sock, 0600);
  struct stat bound_st;
  int have_bound = lstat(spawner_sock, &bound_st) == 0;
  if (listen(lfd, 16) < 0) {
    close(lfd); unlink(spawner_sock);
    fprintf(stderr, "pty-hold --spawner: listen failed\n");
    return 1;
  }
  nonblock(lfd);
  cloexec(lfd);

  while (!spawner_stop) {
    struct pollfd p = { .fd = lfd, .events = POLLIN };
    int pr = poll(&p, 1, 1000);
    if (pr < 0) { if (errno == EINTR) continue; break; }
    if (pr == 0 || !(p.revents & POLLIN)) continue;
    int cfd = accept(lfd, NULL, NULL);
    if (cfd < 0) continue;
    cloexec(cfd);
    handle_spawner_client(cfd, lfd, self_exe, spawner_token);
    close(cfd);
  }
  close(lfd);
  struct stat now_st;
  if (have_bound && lstat(spawner_sock, &now_st) == 0 && now_st.st_dev == bound_st.st_dev && now_st.st_ino == bound_st.st_ino) {
    unlink(spawner_sock);
  }
  return 0;
}

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "--probe-fda") == 0) {
    int r = probe_fda();
    fputs(fda_reply_line(r), stdout);
    return r == 0 ? 1 : 0;
  }
  if (argc == 3 && strcmp(argv[1], "--probe-folder") == 0) {
    int r = probe_folder(argv[2]);
    if (r == -2) { fprintf(stderr, "pty-hold --probe-folder: unknown folder\n"); return 2; }
    fputs(folder_reply_line(r), stdout);
    return r == 0 ? 1 : 0;
  }
  if (argc == 4 && strcmp(argv[1], "--spawner") == 0) return run_spawner(argv[0], argv[2], argv[3]);
  if (argc != 2) {
    fprintf(stderr, "usage: pty-hold <socket>   (the spec on stdin)\n"
                    "       pty-hold --spawner <socket> <token-file>\n"
                    "       pty-hold --probe-folder <desktop|documents|downloads>\n"
                    "       pty-hold --probe-fda\n");
    return 2;
  }
  sock_path = argv[1];
  signal(SIGHUP, SIG_IGN);
  signal(SIGPIPE, SIG_IGN);
  (void)setsid();   /* already a session leader when the daemon started it detached */

  /* The spec. */
  spec = malloc(MAX_SPEC);
  if (!spec) fail("out of memory");
  for (ssize_t r; (r = read(0, spec + spec_len, MAX_SPEC - spec_len)) != 0;) {
    if (r < 0) { if (errno == EINTR) continue; fail("cannot read the spec"); }
    spec_len += (size_t)r;
    if (spec_len == MAX_SPEC) fail("spec too large");
  }
  const char *magic = field();
  if (!magic || strcmp(magic, MAGIC) != 0) fail("not a spec of version 1");
  const char *tok = field(), *c = field(), *r = field(), *rb = field(), *cwd = field(), *file = field(), *ac = field();
  if (!tok || !c || !r || !rb || !cwd || !file || !ac || !*tok) fail("spec incomplete");
  token = strdup(tok);
  cols = (unsigned short)atoi(c); rows = (unsigned short)atoi(r);
  cap = (size_t)atol(rb);
  if (cols < 1 || rows < 1 || cap < 4096 || cap > (256u << 20)) fail("spec out of range");
  int n_args = atoi(ac);
  if (n_args < 1 || n_args > 4096) fail("argc out of range");
  char **args = calloc((size_t)n_args + 1, sizeof *args);
  if (!args || !token) fail("out of memory");
  for (int i = 0; i < n_args; i++) { const char *a = field(); if (!a) fail("spec incomplete"); args[i] = (char *)a; }
  const char *ec = field();
  int n_env = ec ? atoi(ec) : -1;
  if (n_env < 0 || n_env > 65536) fail("envc out of range");
  char **envp = calloc((size_t)n_env + 1, sizeof *envp);
  if (!envp) fail("out of memory");
  for (int i = 0; i < n_env; i++) { const char *e = field(); if (!e) fail("spec incomplete"); envp[i] = (char *)e; }
  ring = malloc(cap);
  if (!ring) fail("out of memory");

  /* The socket first: a holder nobody could reach is no use. */
  struct sockaddr_un addr = { .sun_family = AF_UNIX };
  if (strlen(sock_path) >= sizeof addr.sun_path) fail("socket path too long");
  strcpy(addr.sun_path, sock_path);
  listen_fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (listen_fd < 0) fail("no socket");
  int probe = socket(AF_UNIX, SOCK_STREAM, 0);
  if (probe >= 0 && connect(probe, (struct sockaddr *)&addr, sizeof addr) == 0) fail("another holder has this socket");
  if (probe >= 0) close(probe);
  unlink(sock_path);
  mode_t old = umask(077);
  if (bind(listen_fd, (struct sockaddr *)&addr, sizeof addr) < 0) { umask(old); fail("cannot bind the socket"); }
  umask(old);
  chmod(sock_path, 0600);
  if (listen(listen_fd, 4) < 0) { unlink(sock_path); fail("cannot listen"); }
  nonblock(listen_fd); cloexec(listen_fd);

  /* The program; a pipe that closes on exec says whether exec worked. */
  int ep[2];
  if (pipe(ep) < 0) { unlink(sock_path); fail("no pipe"); }
  cloexec(ep[0]); cloexec(ep[1]);
  struct winsize ws = { .ws_row = rows, .ws_col = cols };
  child = forkpty(&master, NULL, NULL, &ws);
  if (child < 0) { unlink(sock_path); fail("forkpty failed"); }
  if (child == 0) {
    close(ep[0]);
    signal(SIGHUP, SIG_DFL); signal(SIGPIPE, SIG_DFL);
    if (chdir(cwd) < 0) { int e = errno; (void)!write(ep[1], &e, sizeof e); _exit(127); }
    exec_with_path(file, args, envp);
    int e = errno; (void)!write(ep[1], &e, sizeof e);
    _exit(127);
  }
  close(ep[1]);
  int child_errno = 0;
  ssize_t got;
  do got = read(ep[0], &child_errno, sizeof child_errno); while (got < 0 && errno == EINTR);
  close(ep[0]);
  if (got == (ssize_t)sizeof child_errno) {
    waitpid(child, NULL, 0);
    unlink(sock_path);
    char why[300];
    snprintf(why, sizeof why, "cannot start %s: %s", file, strerror(child_errno));
    fail(why);
  }
  nonblock(master); cloexec(master);

  char ready[64];
  snprintf(ready, sizeof ready, "ready %d\n", (int)child);
  say(ready);
  int devnull = open("/dev/null", O_RDWR);
  if (devnull >= 0) { dup2(devnull, 0); dup2(devnull, 1); dup2(devnull, 2); if (devnull > 2) close(devnull); }
  free(spec); spec = NULL;   /* argv and env point into it no more: the child has them */

  long long ended_alone_since = 0;
  for (;;) {
    struct pollfd fds[4];
    int nf = 0, i_listen = -1, i_master = -1, i_client = -1, i_pend = -1;
    /* The pty is read as the daemon keeps up: with a daemon connected and a ring's worth of output not yet sent to
     * it, the pty is left unread and the program waits on its write, as it would on node-pty's — nothing is dropped
     * between them. With no daemon the ring keeps the last of the output, as designed. */
    size_t room = cap > 2 * SEND_CHUNK ? cap - SEND_CHUNK : cap / 2;
    int behind = client >= 0 && authed && end_off - cursor >= room;
    fds[nf] = (struct pollfd){ .fd = listen_fd, .events = POLLIN }; i_listen = nf++;
    if (master >= 0) { fds[nf] = (struct pollfd){ .fd = master, .events = (behind ? 0 : POLLIN) | (inq_len ? POLLOUT : 0) }; i_master = nf++; }
    if (client >= 0) { fds[nf] = (struct pollfd){ .fd = client, .events = POLLIN | (want_write() ? POLLOUT : 0) }; i_client = nf++; }
    if (pend >= 0) { fds[nf] = (struct pollfd){ .fd = pend, .events = POLLIN }; i_pend = nf++; }
    int pr = poll(fds, (nfds_t)nf, 1000);
    if (pr < 0 && errno != EINTR) finish(1);
    if (pr > 0) {
      if (i_master >= 0 && fds[i_master].revents & ((behind ? 0 : POLLIN) | POLLHUP | POLLERR)) read_pty();
      if (i_master >= 0 && master >= 0 && fds[i_master].revents & POLLOUT) write_pty();
      if (i_client >= 0 && client >= 0 && fds[i_client].revents & (POLLIN | POLLHUP | POLLERR)) read_client();
      if (i_pend >= 0 && pend >= 0 && fds[i_pend].revents & (POLLIN | POLLHUP | POLLERR)) read_pend();
      if (fds[i_listen].revents & POLLIN) accept_client();
    }
    reap();
    flush_client();
    if (pend >= 0 && now_ms() - pend_since > HELLO_MS) drop_pend();
    /* Ended and nobody to tell: wait a day for a daemon, then go. */
    if (ended && client < 0) {
      if (!ended_alone_since) ended_alone_since = now_ms();
      else if (now_ms() - ended_alone_since > (long long)LINGER_S * 1000) finish(0);
    } else ended_alone_since = 0;
  }
}
