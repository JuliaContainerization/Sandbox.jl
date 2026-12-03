// The init of the Linux VM in which the macOS helper (`sandbox_vm.c`) runs the launcher.
// It sets up the VM, receives the request from the helper (see `vm_protocol.h`), mounts the
// shares and the persist image, runs the launcher as the calling user, relays its
// standard streams and the signals for it, and reports how it ended.  It stays root,
// since it unmounts the persist image at the end, and it never exits: the helper ends
// the VM once it has the status.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <net/if.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <poll.h>
#include <pty.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/resource.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <linux/vm_sockets.h>  // after sys/socket.h, which it needs
#ifndef AF_VSOCK
#define AF_VSOCK 40  // missing from the headers of glibc before 2.18
#endif
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include "vm_protocol.h"

#define LAUNCHER "/sandbox"
#define MKE2FS "/mke2fs"
#define PERSIST_DEVICE "/dev/vda"

static int ctl = -1, stream_in = -1, stream_out = -1, stream_err = -1;

static const struct { const char *name; int sig; } signals[] = {
#define SIGNAL_ENTRY(name) {#name, SIG##name},
  VM_SIGNALS(SIGNAL_ENTRY)
#undef SIGNAL_ENTRY
};

static int signal_number(const char *name) {
  for (size_t i = 0; i < sizeof(signals) / sizeof(*signals); i++)
    if (strcmp(signals[i].name, name) == 0)
      return signals[i].sig;
  return 0;
}

static const char *signal_name(int sig) {
  for (size_t i = 0; i < sizeof(signals) / sizeof(*signals); i++)
    if (signals[i].sig == sig)
      return signals[i].name;
  return NULL;
}

static int write_all(int fd, const void *buf, size_t len) {
  for (size_t done = 0; done < len;) {
    ssize_t n = write(fd, (const char *)buf + done, len - done);
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0)
      return -1;
    done += n;
  }
  return 0;
}

static int read_all(int fd, void *buf, size_t len) {
  for (size_t done = 0; done < len;) {
    ssize_t n = read(fd, (char *)buf + done, len - done);
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0)
      return -1;
    done += n;
  }
  return 0;
}

static int send_message(uint8_t type, const char *data, uint32_t len) {
  char header[5];
  header[0] = type;
  memcpy(header + 1, &len, 4);
  return write_all(ctl, header, 5) || write_all(ctl, data, len) ? -1 : 0;
}

// Sends a chunk of a standard stream; an empty one ends it.
static int send_chunk(int fd, const char *data, uint32_t len) {
  return write_all(fd, &len, 4) || write_all(fd, data, len) ? -1 : 0;
}

// Resets the VM, which the helper takes for a failure, as it has no status.
static void reset_vm(void) {
  sync();
  reboot(RB_AUTOBOOT);
  for (;;)
    pause();
}

// Never returns: the helper ends the VM.
static void wait_forever(void) {
  for (;;) {
    while (waitpid(-1, NULL, WNOHANG) > 0) {}
    pause();
  }
}

static void report_status(const char *status) {
  if (ctl < 0 || send_message(VM_MSG_STATUS, status, strlen(status)))
    reset_vm();
  wait_forever();
}

// Reports a failure to set up the sandbox: the message goes to the command's stderr if
// that is connected, and to the console otherwise.
static void fail(const char *fmt, ...) {
  char msg[1024];
  va_list ap;
  va_start(ap, fmt);
  int n = vsnprintf(msg, sizeof(msg) - 1, fmt, ap);
  va_end(ap);
  if (n < 0)
    n = 0;
  if (n > (int)sizeof(msg) - 2)
    n = sizeof(msg) - 2;
  int len = snprintf(msg + n, sizeof(msg) - n, "\n") + n;
  if (stream_err < 0 || send_chunk(stream_err, "sandbox: ", 9) || send_chunk(stream_err, msg, len))
    fprintf(stderr, "sandbox: %s", msg);
  if (stream_out >= 0)
    send_chunk(stream_out, "", 0);
  if (stream_err >= 0)
    send_chunk(stream_err, "", 0);
  report_status("E 125");
}

static void mount_or_fail(const char *source, const char *target, const char *type,
                          unsigned long flags, const char *data) {
  if (mkdir(target, 0755) && errno != EEXIST)
    fail("can't create %s: %s", target, strerror(errno));
  if (mount(source, target, type, flags, data))
    fail("can't mount %s on %s: %s", source, target, strerror(errno));
}

static void set_up_vm(void) {
  // The root is virtual and read-only: what the VM needs goes on tmpfs and the like.
  mount("devtmpfs", "/dev", "devtmpfs", MS_NOSUID, NULL);
  mount("proc", "/proc", "proc", MS_NODEV | MS_NOEXEC | MS_NOSUID, NULL);
  mount("sysfs", "/sys", "sysfs", MS_NODEV | MS_NOEXEC | MS_NOSUID, NULL);
  mount("cgroup2", "/sys/fs/cgroup", "cgroup2", MS_NODEV | MS_NOEXEC | MS_NOSUID, NULL);
  mount("tmpfs", "/mnt", "tmpfs", MS_NODEV | MS_NOSUID, "mode=755");
  mount("tmpfs", "/tmp", "tmpfs", MS_NODEV | MS_NOSUID, "mode=1777");

  // As many open files as the kernel allows, as on a host, rather than init's 1024
  struct rlimit nofile = {1 << 20, 1 << 20};
  setrlimit(RLIMIT_NOFILE, &nofile);

  // The loopback interface, and the dummy one through which libkrun's TSI sends what the
  // guest connects to, as libkrun's own init sets them up
  int s = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
  if (s >= 0) {
    struct ifreq ifr = {0};
    strcpy(ifr.ifr_name, "lo");
    ifr.ifr_flags = IFF_UP;
    ioctl(s, SIOCSIFFLAGS, &ifr);
    memset(&ifr, 0, sizeof(ifr));
    strcpy(ifr.ifr_name, "dummy0");
    ifr.ifr_flags = IFF_UP;
    if (ioctl(s, SIOCSIFFLAGS, &ifr) == 0) {
      struct sockaddr_in *addr = (struct sockaddr_in *)&ifr.ifr_addr;
      addr->sin_family = AF_INET;
      inet_pton(AF_INET, "203.0.113.1", &addr->sin_addr);
      ioctl(s, SIOCSIFADDR, &ifr);
      inet_pton(AF_INET, "255.255.255.0", &addr->sin_addr);
      ioctl(s, SIOCSIFNETMASK, &ifr);
    }
    close(s);
  }
}

static int connect_stream(char kind) {
  int s = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
  struct sockaddr_vm addr = {.svm_family = AF_VSOCK, .svm_cid = VMADDR_CID_HOST, .svm_port = VM_PORT};
  if (s < 0 || connect(s, (struct sockaddr *)&addr, sizeof(addr)) || write_all(s, &kind, 1)) {
    fprintf(stderr, "sandbox: can't connect to the host: %s\n", strerror(errno));
    reset_vm();
  }
  return s;
}

// The request, parsed in place.
struct reader { const char *p, *end; bool bad; };

static uint32_t get_u32(struct reader *r) {
  uint32_t v = 0;
  if (r->end - r->p < 4) { r->bad = true; return 0; }
  memcpy(&v, r->p, 4);
  r->p += 4;
  return v;
}

static uint16_t get_u16(struct reader *r) {
  uint16_t v = 0;
  if (r->end - r->p < 2) { r->bad = true; return 0; }
  memcpy(&v, r->p, 2);
  r->p += 2;
  return v;
}

static uint8_t get_u8(struct reader *r) {
  if (r->end - r->p < 1) { r->bad = true; return 0; }
  return (uint8_t)*r->p++;
}

static char *get_string(struct reader *r) {
  uint32_t len = get_u32(r);
  if (r->bad || (size_t)(r->end - r->p) < len) { r->bad = true; return NULL; }
  char *s = malloc(len + 1);
  memcpy(s, r->p, len);
  s[len] = 0;
  r->p += len;
  if (strlen(s) != len) { r->bad = true; return NULL; }
  return s;
}

static char **get_strings(struct reader *r, size_t prefix) {
  uint32_t n = get_u32(r);
  if (r->bad || n > (size_t)(r->end - r->p) / 4) { r->bad = true; return NULL; }
  char **v = calloc(prefix + n + 1, sizeof(*v));
  for (uint32_t i = 0; i < n && !r->bad; i++)
    v[prefix + i] = get_string(r);
  return v;
}

// Reads a message from the control connection; returns its type and sets `data` and
// `len` to its contents, which stay valid until the next call.
static uint8_t read_message(char **data, uint32_t *len) {
  static char *buf = NULL;
  char header[5];
  if (read_all(ctl, header, 5))
    return 0;
  memcpy(len, header + 1, 4);
  if (*len > (64u << 20))
    return 0;
  free(buf);
  buf = malloc(*len + 1);
  if (read_all(ctl, buf, *len))
    return 0;
  buf[*len] = 0;
  *data = buf;
  return header[0];
}

static void mount_shares(struct reader *r) {
  uint32_t n = get_u32(r);
  for (uint32_t i = 0; i < n && !r->bad; i++) {
    char *tag = get_string(r);
    uint8_t kind = get_u8(r);
    char *name = get_string(r);
    if (r->bad)
      break;
    if (!*tag || strchr(tag, '/') || strchr(name, '/') || kind > VM_SHARE_FILE_RW)
      fail("bad share \"%s\"", tag);
    bool ro = kind == VM_SHARE_DIR || kind == VM_SHARE_FILE;
    char path[256];
    snprintf(path, sizeof(path), "/mnt/%s", tag);
    if (kind == VM_SHARE_DIR || kind == VM_SHARE_DIR_RW) {
      mount_or_fail(tag, path, "virtiofs", ro ? MS_RDONLY : 0, NULL);
      continue;
    }
    // A single file: its directory is shared, and mounted where the sandbox doesn't see
    // it; only the file is bound where the launcher looks for it.
    char dir[256], file[512];
    snprintf(dir, sizeof(dir), "/mnt/.%s", tag);
    mount_or_fail(tag, dir, "virtiofs", ro ? MS_RDONLY : 0, NULL);
    snprintf(file, sizeof(file), "%s/%s", dir, name);
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0)
      fail("can't create %s: %s", path, strerror(errno));
    close(fd);
    if (mount(file, path, NULL, MS_BIND, NULL))
      fail("can't bind %s: %s", file, strerror(errno));
    if (ro && mount(NULL, path, NULL, MS_REMOUNT | MS_BIND | MS_RDONLY, NULL))
      fail("can't make %s read-only: %s", path, strerror(errno));
  }
}

// Runs the static mke2fs on the new persist image.  The image is a new sparse file, so
// it reads as zeros, and its inode tables needn't be written.
static void format_persist(void) {
  pid_t pid = fork();
  if (pid == 0) {
    int null = open("/dev/null", O_WRONLY);
    dup2(null, 1);
    char *argv[] = {MKE2FS, "-q", "-F", "-t", "ext4", "-m", "0",
                    "-E", "lazy_itable_init=1,lazy_journal_init=1,assume_storage_prezeroed=1",
                    PERSIST_DEVICE, NULL};
    execv(MKE2FS, argv);
    _exit(127);
  }
  int status;
  if (pid < 0 || waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status))
    fail("can't format the persist image");
}

// The terminal's size, as the host last said, if the launcher gets a terminal
static uint16_t tty_size[2];

static void mount_persist(uint8_t persist, uid_t uid, gid_t gid) {
  if (persist == VM_PERSIST_NEW)
    format_persist();
  mount_or_fail(PERSIST_DEVICE, VM_PERSIST_MOUNT, "ext4", MS_NODEV | MS_NOSUID, NULL);
  if (persist == VM_PERSIST_NEW) {
    if (mkdir(VM_PERSIST_DIR, 0700) || chown(VM_PERSIST_DIR, uid, gid))
      fail("can't create %s: %s", VM_PERSIST_DIR, strerror(errno));
    sync();
    // Wait until the host has put the image in place, so that a run killed before
    // leaves an image that later runs will discard.
    char *data;
    uint32_t len;
    if (send_message(VM_MSG_FORMATTED, "", 0))
      fail("lost the host");
    for (;;) {
      uint8_t type = read_message(&data, &len);
      if (type == VM_MSG_PUBLISHED)
        break;
      if (type == VM_MSG_WINSIZE && len == 4)
        memcpy(tty_size, data, 4);
      if (type == VM_MSG_SIGNAL) {
        // The command hasn't started: end as it would have, killed by the signal.
        umount(VM_PERSIST_MOUNT);
        sync();
        char status[32];
        snprintf(status, sizeof(status), "K %s", data);
        if (stream_out >= 0) send_chunk(stream_out, "", 0);
        if (stream_err >= 0) send_chunk(stream_err, "", 0);
        report_status(status);
      }
      if (type == 0)
        fail("lost the host");
    }
  }
}

// A one-way relay between a file descriptor and a connection, with a buffer of what it
// has read but not yet written.
struct relay {
  int from, to;
  bool chunked_from, chunked_to;  // the connection's side, in chunks
  char buf[65536];
  size_t len, off;
  uint32_t chunk_left;            // of the chunk being read
  uint32_t header;                // the next chunk's length, as far as it has come
  size_t header_len;
  int64_t credit;                 // what the host takes yet, for output
  bool eof, done;                 // `from` has ended; and everything has been written
  bool end_chunk;                 // an empty chunk is to follow what is buffered
};

static void set_nonblocking(int fd) { fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK); }

// Reads from the relay's source, if its buffer is empty.
static void relay_read(struct relay *r) {
  if (r->len > r->off || r->eof)
    return;
  r->len = r->off = 0;
  if (r->chunked_from) {
    if (r->chunk_left == 0) {
      ssize_t n = read(r->from, (char *)&r->header + r->header_len, 4 - r->header_len);
      if (n < 0 && (errno == EAGAIN || errno == EINTR))
        return;
      if (n <= 0) { r->eof = true; return; }  // lost the host
      if ((r->header_len += n) < 4)
        return;
      r->header_len = 0;
      if (r->header == 0) { r->eof = true; return; }
      r->chunk_left = r->header;
    }
    ssize_t n = read(r->from, r->buf, r->chunk_left < sizeof(r->buf) ? r->chunk_left : sizeof(r->buf));
    if (n < 0 && (errno == EAGAIN || errno == EINTR))
      return;
    if (n <= 0) { r->eof = true; return; }
    r->chunk_left -= n;
    r->len = n;
  } else {
    // room for the chunk's length in front, and no more than the host takes
    if (r->credit < 5)
      return;
    size_t max = sizeof(r->buf) - 4;
    if ((int64_t)max > r->credit - 4)
      max = r->credit - 4;
    ssize_t n = read(r->from, r->buf + 4, max);
    if (n < 0 && (errno == EAGAIN || errno == EINTR))
      return;
    if (n < 0)
      n = 0;
    uint32_t len = n;
    memcpy(r->buf, &len, 4);
    r->len = 4 + n;
    r->credit -= r->len;
    if (n == 0)
      r->eof = true;
  }
}

// Writes what the relay has buffered, as far as its destination takes it.
static void relay_write(struct relay *r) {
  if (r->off == r->len && r->end_chunk) {
    memset(r->buf, 0, 4);
    r->off = 0;
    r->len = 4;
    r->end_chunk = false;
  }
  while (r->off < r->len) {
    ssize_t n = write(r->to, r->buf + r->off, r->len - r->off);
    if (n < 0 && errno == EINTR)
      continue;
    if (n < 0 && errno == EAGAIN)
      return;
    if (n <= 0) {
      // The reader is gone: drop the rest.  For stdin, the command closed it; for
      // output, the host's reader closed it, and closing the pipe tells the command.
      r->off = r->len;
      if (!r->chunked_to) { close(r->to); r->to = -1; }
      else { close(r->from); r->from = -1; r->eof = true; }
      break;
    }
    r->off += n;
  }
  if (r->off == r->len && r->end_chunk)
    return relay_write(r);
  if (r->off == r->len && r->eof && !r->done) {
    r->done = true;
    if (!r->chunked_to && r->to >= 0) { close(r->to); r->to = -1; }
  }
}

// Reports how the launcher ended, once the persist image is clean.  A failure to
// unmount it is in the status, as the output streams may be in the middle of a chunk.
static void finish(int status) {
  char msg[160];
  if (umount(VM_PERSIST_MOUNT) && errno != EINVAL && errno != ENOENT)
    snprintf(msg, sizeof(msg), "E 125 can't unmount the persist image: %s", strerror(errno));
  else if (WIFSIGNALED(status) && signal_name(WTERMSIG(status)))
    snprintf(msg, sizeof(msg), "K %s", signal_name(WTERMSIG(status)));
  else  // a signal the host may not have is a shell's 128 + its number
    snprintf(msg, sizeof(msg), "E %d", WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status));
  sync();
  send_message(VM_MSG_STATUS, msg, strlen(msg));
}

// Opens a pseudo-terminal of the given size for the launcher, on a devpts of the VM's
// own: the sandbox mounts another instance, in which this one doesn't appear, so in
// there it is a terminal without a name, as the host's terminal is on Linux.
static void open_tty(int *master, int *slave, uid_t uid, gid_t gid) {
  mount_or_fail("devpts", "/dev/pts", "devpts", MS_NOSUID | MS_NOEXEC, "mode=0620,ptmxmode=0666");
  struct winsize ws = {.ws_row = tty_size[0], .ws_col = tty_size[1]};
  if (openpty(master, slave, NULL, NULL, &ws))
    fail("can't open a pseudo-terminal: %s", strerror(errno));
  fcntl(*master, F_SETFD, FD_CLOEXEC);
  fcntl(*slave, F_SETFD, FD_CLOEXEC);
  if (fchown(*slave, uid, gid))
    fail("can't give the terminal to %u:%u: %s", uid, gid, strerror(errno));
}

// Runs the launcher, and relays until it has ended and its output has been sent.  The
// status goes first, so that the host can end a cancelled run without its output.
static void run(char **argv, char **env, uid_t uid, gid_t gid, bool tty) {
  // With a terminal, its slave is all three of the launcher's streams, and the master
  // takes the input and gives the output; `in[1]` is a copy of it, which the relay of
  // stdin may close.  The stderr stream has nothing to carry.
  int in[2], out[2], err[2] = {-1, -1};
  if (tty) {
    open_tty(&out[0], &in[0], uid, gid);
    out[1] = err[1] = in[0];
    if ((in[1] = fcntl(out[0], F_DUPFD_CLOEXEC, 0)) < 0)
      fail("can't duplicate the terminal: %s", strerror(errno));
  } else if (pipe2(in, O_CLOEXEC) || pipe2(out, O_CLOEXEC) || pipe2(err, O_CLOEXEC)) {
    fail("can't create pipes: %s", strerror(errno));
  }

  sigset_t chld;
  sigemptyset(&chld);
  sigaddset(&chld, SIGCHLD);
  sigprocmask(SIG_BLOCK, &chld, NULL);
  int sfd = signalfd(-1, &chld, SFD_CLOEXEC | SFD_NONBLOCK);
  if (sfd < 0)
    fail("signalfd: %s", strerror(errno));

  // The pipes are the command's standard streams, which it may open again through
  // /proc/self/fd, as the user it runs as.
  int ends[] = {in[0], out[0], err[0]};
  for (int i = 0; i < 3 && !tty; i++)
    if (fchown(ends[i], uid, gid))
      fail("can't give the pipes to %u:%u: %s", uid, gid, strerror(errno));

  pid_t pid = fork();
  if (pid == 0) {
    sigprocmask(SIG_UNBLOCK, &chld, NULL);
    signal(SIGPIPE, SIG_DFL);
    // The launcher leads a session of its own, with the terminal as its controlling one
    // and its process group in the foreground, as a login shell would.
    if (tty && (setsid() < 0 || ioctl(in[0], TIOCSCTTY, 0)))
      _exit(125);
    if (dup2(in[0], 0) < 0 || dup2(out[1], 1) < 0 || dup2(err[1], 2) < 0)
      _exit(125);
    if (setgroups(0, NULL) || setgid(gid) || setuid(uid)) {
      dprintf(2, "sandbox: can't become %u:%u: %s\n", uid, gid, strerror(errno));
      _exit(125);
    }
    execve(LAUNCHER, argv, env);
    dprintf(2, "sandbox: can't run the launcher: %s\n", strerror(errno));
    _exit(125);
  }
  if (pid < 0)
    fail("can't fork: %s", strerror(errno));
  close(in[0]);
  if (!tty) { close(out[1]); close(err[1]); }

  struct relay relays[3] = {
    {.from = stream_in, .to = in[1], .chunked_from = true},
    {.from = out[0], .to = stream_out, .chunked_to = true, .credit = VM_WINDOW},
    {.from = err[0], .to = stream_err, .chunked_to = true, .credit = VM_WINDOW},
  };
  for (int i = 0; i < 3; i++) {
    if (relays[i].from >= 0)
      set_nonblocking(relays[i].from);
    set_nonblocking(relays[i].to);
  }
  if (tty) {
    // The stderr stream ends right away.  Once the launcher and what it started have
    // all closed the terminal, reading the master fails, which ends the stdout stream.
    relays[2].eof = relays[2].end_chunk = true;
    relay_write(&relays[2]);
  }
  int status = 0;
  bool exited = false;
  char *data;
  uint32_t len;
  // Done when the launcher has exited and its output is sent; stdin may still be open.
  bool reported = false;
  while (!(reported && relays[1].done && relays[2].done)) {
    if (exited && !reported) {
      finish(status);
      reported = true;
      continue;
    }
    struct pollfd p[5] = {{ctl, POLLIN, 0}, {sfd, POLLIN, 0}};
    int np = 2, polled[3];
    for (int i = 0; i < 3; i++) {
      struct relay *r = &relays[i];
      polled[i] = -1;
      if (r->done)
        continue;
      if (r->off < r->len) {
        if (r->to >= 0) { polled[i] = np; p[np++] = (struct pollfd){r->to, POLLOUT, 0}; }
      } else if (!r->eof && r->from >= 0 && (r->chunked_from || r->credit >= 5)) {
        polled[i] = np; p[np++] = (struct pollfd){r->from, POLLIN, 0};
      }
    }
    if (poll(p, np, -1) < 0 && errno != EINTR)
      fail("poll: %s", strerror(errno));
    if (p[0].revents) {
      uint8_t type = read_message(&data, &len);
      if (type == VM_MSG_SIGNAL) {
        int sig = signal_number(data);
        if (sig && !exited)
          kill(pid, sig);
      } else if (type == VM_MSG_WINSIZE && len == 4) {
        // Resizing the terminal signals its foreground process group.
        uint16_t size[2];
        memcpy(size, data, 4);
        struct winsize ws = {.ws_row = size[0], .ws_col = size[1]};
        if (tty && relays[1].from >= 0)
          ioctl(relays[1].from, TIOCSWINSZ, &ws);
      } else if ((type == VM_MSG_CREDIT && len == 5) || (type == VM_MSG_CLOSED && len == 1)) {
        struct relay *r = data[0] == VM_STREAM_STDOUT ? &relays[1] :
                          data[0] == VM_STREAM_STDERR ? &relays[2] : NULL;
        if (r && type == VM_MSG_CREDIT) {
          uint32_t n;
          memcpy(&n, data + 1, 4);
          r->credit += n;
        } else if (r && r->from >= 0) {
          // Closing our end tells the command, and the stream ends with what it has.
          // A terminal hangs up once its master's copy for stdin is closed too.
          close(r->from);
          r->from = -1;
          if (tty && r == &relays[1] && relays[0].to >= 0) {
            close(relays[0].to);
            relays[0].to = -1;
          }
          r->end_chunk = !r->eof;
          r->eof = true;
        }
      } else if (type == 0) {
        // The host is gone, and with it the VM soon.
        kill(pid, SIGKILL);
        ctl = -1;
        wait_forever();
      }
    }
    if (p[1].revents) {
      struct signalfd_siginfo si;
      while (read(sfd, &si, sizeof(si)) > 0) {}
      int st;
      pid_t w;
      while ((w = waitpid(-1, &st, WNOHANG)) > 0)
        if (w == pid) { status = st; exited = true; }
    }
    for (int i = 0; i < 3; i++) {
      if (polled[i] >= 0 && (p[polled[i]].revents & (POLLIN | POLLHUP | POLLERR)) && relays[i].off == relays[i].len)
        relay_read(&relays[i]);
      relay_write(&relays[i]);
    }
  }

  wait_forever();
}

int main(void) {
  if (getpid() != 1) {
    fprintf(stderr, "sandbox_init is the init of the VM that the macOS helper starts\n");
    return 125;
  }
  signal(SIGPIPE, SIG_IGN);
  set_up_vm();

  ctl = connect_stream(VM_STREAM_CONTROL);
  stream_in = connect_stream(VM_STREAM_STDIN);
  stream_out = connect_stream(VM_STREAM_STDOUT);
  stream_err = connect_stream(VM_STREAM_STDERR);

  char *data;
  uint32_t len;
  uint8_t type = read_message(&data, &len);
  if (type != VM_MSG_REQUEST)
    fail("no request from the host");
  struct reader r = {data, data + len, false};
  uint32_t version = get_u32(&r);
  if (version != VM_PROTOCOL_VERSION)
    fail("the helper speaks version %u of the protocol, and the VM's init %u", version, VM_PROTOCOL_VERSION);
  uid_t uid = get_u32(&r);
  gid_t gid = get_u32(&r);
  uint8_t persist = get_u8(&r);
  uint8_t tty = get_u8(&r);
  tty_size[0] = get_u16(&r);
  tty_size[1] = get_u16(&r);
  mount_shares(&r);
  char **argv = get_strings(&r, 1);
  char **env = get_strings(&r, 0);
  if (r.bad || r.p != r.end || persist > VM_PERSIST_NEW || tty > 1)
    fail("bad request from the host");
  argv[0] = LAUNCHER;

  if (persist != VM_PERSIST_NONE)
    mount_persist(persist, uid, gid);
  run(argv, env, uid, gid, tty);
}
