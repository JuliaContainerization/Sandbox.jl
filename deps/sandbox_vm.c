// The macOS helper of Sandbox.jl: runs the Linux launcher in a libkrun VM, one VM per
// command.  It boots the VM with `sandbox_init` as its init, shares the host directories
// the launcher needs, attaches the persist image, sends the request (see `vm_protocol.h`),
// relays the standard streams and the signals it gets, and ends as the command ended:
// with its exit code, or killed by the same signal.  If the VM ends without a status,
// it exits with 125.
//
// When its standard streams are all a terminal, and it is in the terminal's foreground,
// the command gets a terminal in the VM, as with `docker run -t`, and ours is raw while
// the command runs, so that what the user types, Ctrl-C and Ctrl-Z included, goes to the
// command as it is.  One helper at a time has a terminal: another one gets pipes.
//
//   sandbox_vm --guest DIR [--verbose] [--persist DIR] [--share TAG=PATH]...
//              [--rw-share TAG=PATH]... [--env NAME=VALUE]... -- LAUNCHER_ARGS...
//
// DIR holds the guest's static `sandbox_init`, `sandbox` (the launcher) and `mke2fs`.  The
// guest mounts a share at /mnt/TAG; a PATH that is a file is shared through its directory
// and appears as that file, and a PATH that doesn't exist is left out.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <libkrun.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/ioctl.h>
#include <sys/un.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#include "vm_protocol.h"

// The persist image's size: it is sparse, and only takes what the sandbox writes.
#define PERSIST_SIZE (256ull << 30)

static const struct { const char *name; int sig; } signals[] = {
#define SIGNAL_ENTRY(name) {#name, SIG##name},
  VM_SIGNALS(SIGNAL_ENTRY)
#undef SIGNAL_ENTRY
};
static const int forwarded[] = {SIGHUP, SIGINT, SIGQUIT, SIGTERM, SIGUSR1, SIGUSR2};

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

static bool verbose = false;
static int signal_pipe[2] = {-1, -1}, listener = -1;
static char socket_dir[PATH_MAX], socket_path[sizeof(((struct sockaddr_un *)0)->sun_path)];
static char persist_new[PATH_MAX], persist_image[PATH_MAX];
static int persist_dir_fd = -1;
static volatile bool have_status = false;
// The signals we passed on: a command they killed was cancelled.
static bool forwarded_signals[NSIG];
// The output streams' threads write a byte here when they are done.
static int done_pipe[2] = {-1, -1};

// The request, as the guest reads it, and where in it the terminal's size goes.
static char *request;
static size_t request_len, request_cap, request_size_at;

// Whether the command runs on a terminal, our terminal's own settings, and whether it is
// raw now.  A process of our own, the watcher, restores the terminal should we die while
// it is raw: libkrun ends the process with `_exit` when the VM resets, and nothing runs
// when we are killed.  We tell it each change on `watch_fd`.
static bool tty = false;
static struct termios saved_termios;
static volatile bool raw = false;
static pid_t watcher = -1;
static int watch_fd = -1;
struct watch_record { bool raw; struct termios saved; };

static void tell_watcher(bool now_raw) {
  struct watch_record r = {now_raw, saved_termios};
  if (watch_fd >= 0)
    (void)!write(watch_fd, &r, sizeof(r));  // atomic, being less than PIPE_BUF
}

static void make_raw(void) {
  // Only in the foreground: a shell that put us in the background has the terminal, and
  // may have changed its settings meanwhile.
  if (!tty || raw || tcgetpgrp(0) != getpgrp() || tcgetattr(0, &saved_termios))
    return;
  struct termios t = saved_termios;
  cfmakeraw(&t);
  tell_watcher(true);
  if (tcsetattr(0, TCSANOW, &t) == 0)
    raw = true;
  else
    tell_watcher(false);
}

static void restore_terminal(void) {
  if (raw) {
    tcsetattr(0, TCSANOW, &saved_termios);
    raw = false;
    tell_watcher(false);
  }
}

// Restores the terminal for good, and waits for the watcher to end.
static void release_terminal(void) {
  static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
  pthread_mutex_lock(&lock);
  restore_terminal();
  if (watch_fd >= 0) {
    close(watch_fd);
    watch_fd = -1;
    waitpid(watcher, NULL, 0);
  }
  pthread_mutex_unlock(&lock);
}

// Opens our controlling terminal by its own name, which the descriptors we inherited
// may not have, such as /dev/tty.
static int open_controlling_terminal(void) {
  struct kinfo_proc kp;
  size_t len = sizeof(kp);
  int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
  if (sysctl(mib, 4, &kp, &len, NULL, 0) || kp.kp_eproc.e_tdev == NODEV)
    return -1;
  char path[PATH_MAX];
  snprintf(path, sizeof(path), "/dev/%s", devname(kp.kp_eproc.e_tdev, S_IFCHR));
  return open(path, O_RDONLY | O_NOCTTY | O_CLOEXEC);
}

// Whether the command may get a terminal: our standard streams are all our controlling
// terminal, we are in its foreground, and no other helper has it.  One that has it has
// its input as well, so we give the command none.
static bool stdin_taken = false;
static bool take_terminal(void) {
  if (!isatty(0) || tcgetpgrp(0) < 0)
    return false;
  int lock = open_controlling_terminal();
  if (lock < 0)
    return false;
  if (flock(lock, LOCK_EX | LOCK_NB)) {
    close(lock);
    stdin_taken = true;
    return false;
  }
  int watch[2] = {-1, -1};
  // (tcgetpgrp fails on a terminal that isn't our controlling one)
  if (tcgetpgrp(0) != getpgrp() || tcgetpgrp(1) != getpgrp() || tcgetpgrp(2) != getpgrp() ||
      tcgetattr(0, &saved_termios) ||
      pipe(watch) || (watcher = fork()) < 0) {
    close(lock);
    if (watch[0] >= 0) { close(watch[0]); close(watch[1]); }
    return false;
  }
  if (watcher == 0) {
    // Out of the job, which a shell may kill whole, and so without a controlling terminal:
    // it restores the terminal through the lock's descriptor, and keeps the lock until it
    // is done.
    setsid();
    close(0);
    close(1);
    close(2);
    close(watch[1]);
    const int ignored[] = {SIGHUP, SIGINT, SIGQUIT, SIGTERM, SIGUSR1, SIGUSR2, SIGPIPE};
    for (size_t k = 0; k < sizeof(ignored) / sizeof(*ignored); k++)
      signal(ignored[k], SIG_IGN);
    struct watch_record r = {false}, next;
    ssize_t n;
    while ((n = read(watch[0], &next, sizeof(next))) != 0) {
      if (n == sizeof(next))
        r = next;
      else if (n < 0 && errno != EINTR)
        break;
    }
    // Unless someone has changed the terminal since
    struct termios now, raw_mode = r.saved;
    cfmakeraw(&raw_mode);
    if (r.raw && tcgetattr(lock, &now) == 0 && now.c_iflag == raw_mode.c_iflag &&
        now.c_oflag == raw_mode.c_oflag && now.c_cflag == raw_mode.c_cflag &&
        (now.c_lflag & ~PENDIN) == raw_mode.c_lflag &&
        memcmp(now.c_cc, raw_mode.c_cc, sizeof(now.c_cc)) == 0 &&
        now.c_ispeed == raw_mode.c_ispeed && now.c_ospeed == raw_mode.c_ospeed)
      tcsetattr(lock, TCSANOW, &r.saved);
    _exit(0);
  }
  // `lock` stays open, and the terminal ours, as long as we live
  close(watch[0]);
  watch_fd = watch[1];
  fcntl(watch_fd, F_SETFD, FD_CLOEXEC);
  return true;
}

static void cleanup(void) {
  if (socket_path[0]) { unlink(socket_path); socket_path[0] = 0; }
  if (socket_dir[0]) { rmdir(socket_dir); socket_dir[0] = 0; }
}

static void die(const char *fmt, ...) {
  release_terminal();
  va_list ap;
  va_start(ap, fmt);
  fprintf(stderr, "sandbox: ");
  vfprintf(stderr, fmt, ap);
  fprintf(stderr, "\n");
  va_end(ap);
  cleanup();
  have_status = true;
  _exit(125);
}

// Ends this process as the command ended: by its signal, with the default action.
static void die_by(int sig) {
  cleanup();
  release_terminal();
  have_status = true;
  signal(sig, SIG_DFL);
  sigset_t set;
  sigemptyset(&set);
  sigaddset(&set, sig);
  pthread_sigmask(SIG_UNBLOCK, &set, NULL);
  raise(sig);
  _exit(128 + sig);
}

static void on_signal(int sig) {
  int saved = errno;
  unsigned char b = sig;
  (void)!write(signal_pipe[1], &b, 1);  // non-blocking: a full pipe has signals enough
  errno = saved;
}

// libkrun exits the process when the VM ends, which is never how the command ended.
static void on_exit_guard(void) {
  if (!have_status) {
    release_terminal();
    fprintf(stderr, "sandbox: the VM ended without a status\n");
    cleanup();
    _exit(125);
  }
}

static int write_all(int fd, const void *buf, size_t len) {
  for (size_t done = 0; done < len;) {
    ssize_t n = write(fd, (const char *)buf + done, len - done);
    if (n < 0 && errno == EINTR)
      continue;
    // Whoever shares our output's open file description may have made it non-blocking
    if (n < 0 && errno == EAGAIN) {
      struct pollfd p = {fd, POLLOUT, 0};
      poll(&p, 1, -1);
      continue;
    }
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

static void put(const void *data, size_t len) {
  if (request_len + len > request_cap) {
    request_cap = 2 * (request_len + len);
    request = realloc(request, request_cap);
  }
  memcpy(request + request_len, data, len);
  request_len += len;
}
static void put_u32(uint32_t v) { put(&v, 4); }
static void put_u8(uint8_t v) { put(&v, 1); }
static void put_string(const char *s) { put_u32(strlen(s)); put(s, strlen(s)); }

// The control connection, which the streams' threads write to as well.
static int ctl = -1;
static pthread_mutex_t ctl_lock = PTHREAD_MUTEX_INITIALIZER;

static int send_message(uint8_t type, const char *data, uint32_t len) {
  char header[5];
  header[0] = type;
  memcpy(header + 1, &len, 4);
  pthread_mutex_lock(&ctl_lock);
  int r = write_all(ctl, header, 5) || write_all(ctl, data, len) ? -1 : 0;
  pthread_mutex_unlock(&ctl_lock);
  return r;
}

// The standard streams, one thread each.  `complete` says that an output stream ended
// with its end chunk, rather than with a lost connection.
struct stream { int fd, conn; char kind; pthread_t thread; bool complete; };

// Tells the guest that `n` more bytes of an output stream are through.
static void credit(struct stream *s, uint32_t n) {
  char msg[5] = {s->kind};
  memcpy(msg + 1, &n, 4);
  send_message(VM_MSG_CREDIT, msg, 5);
}

static void *relay(void *arg) {
  struct stream *s = arg;
  static __thread char buf[65536];
  if (s->kind == VM_STREAM_STDIN) {
    for (;;) {
      ssize_t n = read(s->fd, buf, sizeof(buf));
      if (n < 0 && errno == EINTR)
        continue;
      // Our input may be non-blocking too (see `write_all`)
      if (n < 0 && errno == EAGAIN) {
        struct pollfd p = {s->fd, POLLIN, 0};
        poll(&p, 1, -1);
        continue;
      }
      uint32_t len = n > 0 ? n : 0;
      if (write_all(s->conn, &len, 4) || write_all(s->conn, buf, len) || len == 0)
        return NULL;
    }
  }
  // Output: whatever happens to our reader, read everything the guest sends, since
  // libkrun stops the VM while this socket is full.
  bool writing = true;
  for (;;) {
    uint32_t len;
    if (read_all(s->conn, &len, 4))
      break;
    if (len == 0) {
      s->complete = true;
      break;
    }
    credit(s, 4);
    while (len > 0) {
      ssize_t n = read(s->conn, buf, len < sizeof(buf) ? len : sizeof(buf));
      if (n < 0 && errno == EINTR)
        continue;
      if (n <= 0)
        goto done;
      len -= n;
      if (writing && write_all(s->fd, buf, n)) {
        // The reader is gone: the guest closes the command's end of the pipe.
        writing = false;
        send_message(VM_MSG_CLOSED, &s->kind, 1);
      }
      credit(s, n);
    }
  }
done:
  (void)!write(done_pipe[1], "", 1);
  return NULL;
}

static void get_size(uint16_t size[2]) {
  struct winsize ws = {0};
  ioctl(1, TIOCGWINSZ, &ws);
  size[0] = ws.ws_row;
  size[1] = ws.ws_col;
}

// Handles a signal about our terminal, and returns whether it was one.  Stopping us stops
// the VM, and the terminal is the shell's until we continue.
static bool terminal_signal(int sig) {
  if (!tty)
    return false;
  if (sig == SIGWINCH || sig == SIGCONT) {
    if (sig == SIGCONT)
      make_raw();
    uint16_t size[2];
    get_size(size);
    send_message(VM_MSG_WINSIZE, (const char *)size, 4);
    return true;
  }
  if (sig == SIGTSTP) {
    restore_terminal();
    kill(getpid(), SIGSTOP);
    return true;
  }
  return false;
}

// How long the VM may take to boot and connect.
#define BOOT_TIMEOUT 60

static int accept_stream(char *kind, time_t deadline) {
  for (;;) {
    struct pollfd p[2] = {{signal_pipe[0], POLLIN, 0}, {listener, POLLIN, 0}};
    time_t left = deadline - time(NULL);
    if (left <= 0)
      die("the VM didn't start within %d seconds", BOOT_TIMEOUT);
    if (poll(p, 2, left * 1000) <= 0)
      continue;
    if (p[0].revents) {
      // The command hasn't started: end the run here.
      unsigned char sig;
      if (read(signal_pipe[0], &sig, 1) == 1)
        die_by(sig);
    }
    if (p[1].revents) {
      int conn = accept(listener, NULL, NULL);
      if (conn < 0)
        continue;
      if (read_all(conn, kind, 1)) { close(conn); continue; }
      return conn;
    }
  }
}

static void *control(void *arg) {
  (void)arg;
  int conns[4] = {-1, -1, -1, -1};
  const char kinds[4] = {VM_STREAM_CONTROL, VM_STREAM_STDIN, VM_STREAM_STDOUT, VM_STREAM_STDERR};
  time_t deadline = time(NULL) + BOOT_TIMEOUT;
  for (int got = 0; got < 4;) {
    char kind;
    int conn = accept_stream(&kind, deadline);
    for (int i = 0; i < 4; i++)
      if (kind == kinds[i] && conns[i] < 0) { conns[i] = conn; got++; conn = -1; break; }
    if (conn >= 0)
      die("unexpected connection from the VM");
  }
  // Nothing connects again: leave nothing behind, even if this process is killed.
  close(listener);
  cleanup();

  ctl = conns[0];
  if (tty) {
    // Raw mode turns off the terminal's own signals; others still come.  We restore the
    // terminal when we stop, and even from the background.
    signal(SIGWINCH, on_signal);
    signal(SIGTSTP, on_signal);
    signal(SIGCONT, on_signal);
    signal(SIGTTOU, SIG_IGN);
    uint16_t size[2];
    get_size(size);
    memcpy(request + request_size_at, size, 4);
    make_raw();
  }
  if (send_message(VM_MSG_REQUEST, request, request_len))
    die("lost the VM");
  // Without input, reading fails at once, which ends the stdin stream
  struct stream streams[3] = {{.fd = stdin_taken ? -1 : 0, .conn = conns[1], .kind = VM_STREAM_STDIN},
                              {.fd = 1, .conn = conns[2], .kind = VM_STREAM_STDOUT},
                              {.fd = 2, .conn = conns[3], .kind = VM_STREAM_STDERR}};
  for (int i = 0; i < 3; i++)
    if (pthread_create(&streams[i].thread, NULL, relay, &streams[i]))
      die("can't create a thread");

  for (;;) {
    struct pollfd p[2] = {{signal_pipe[0], POLLIN, 0}, {ctl, POLLIN, 0}};
    if (poll(p, 2, -1) < 0)
      continue;
    if (p[0].revents) {
      unsigned char sig;
      if (read(signal_pipe[0], &sig, 1) == 1 && !terminal_signal(sig) && signal_name(sig)) {
        send_message(VM_MSG_SIGNAL, signal_name(sig), strlen(signal_name(sig)));
        forwarded_signals[sig] = true;
      }
    }
    if (!p[1].revents)
      continue;
    char header[5];
    uint32_t len;
    if (read_all(ctl, header, 5))
      die("the VM ended without a status");
    memcpy(&len, header + 1, 4);
    char data[256] = {0};
    if (len >= sizeof(data) || read_all(ctl, data, len))
      die("bad message from the VM");
    if (header[0] == VM_MSG_FORMATTED) {
      // The new image is ready: put it in place, durably, before the command can use it.
      if (rename(persist_new, persist_image) || fsync(persist_dir_fd))
        die("can't put the persist image in place: %s", strerror(errno));
      send_message(VM_MSG_PUBLISHED, "", 0);
    } else if (header[0] == VM_MSG_STATUS) {
      // "K <signal>", or "E <code>" with an optional message
      int sig = data[0] == 'K' && data[1] == ' ' ? signal_number(data + 2) : 0;
      long code = 0;
      char *message = NULL;
      if (!sig) {
        if (data[0] != 'E' || data[1] != ' ' || data[2] < '0' || data[2] > '9')
          die("bad status \"%s\" from the VM", data);
        code = strtol(data + 2, &message, 10);
        if (code > 255 || (*message && *message != ' '))
          die("bad status \"%s\" from the VM", data);
        message = *message ? message + 1 : NULL;
      }
      // All output first, then the status.  But a command killed by a signal we passed
      // on was cancelled: as on Linux, it ends without waiting for its output to be read,
      // and so does one whose output is still unread when another signal comes.
      int ended = 0;
      while (!(sig && forwarded_signals[sig]) && ended < 2) {
        struct pollfd w[2] = {{signal_pipe[0], POLLIN, 0}, {done_pipe[0], POLLIN, 0}};
        if (poll(w, 2, -1) < 0)
          continue;
        unsigned char s;
        if (w[0].revents && read(signal_pipe[0], &s, 1) == 1 && !terminal_signal(s))
          break;
        char b;
        if (w[1].revents && read(done_pipe[0], &b, 1) == 1)
          ended++;
      }
      if (ended == 2 && !(streams[1].complete && streams[2].complete))
        die("lost some of the command's output");
      have_status = true;
      if (sig)
        die_by(sig);
      release_terminal();
      if (message)
        fprintf(stderr, "sandbox: %s\n", message);
      cleanup();
      _exit(code);
    } else {
      die("bad message from the VM");
    }
  }
}

// Locks the persist directory for this run, and prepares its image.
static uint8_t open_persist(const char *dir) {
  persist_dir_fd = open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (persist_dir_fd < 0)
    die("can't open the persist directory %s: %s", dir, strerror(errno));
  if (flock(persist_dir_fd, LOCK_EX | LOCK_NB)) {
    if (errno == EWOULDBLOCK)
      die("the persist directory %s is in use by another sandbox", dir);
    die("can't lock the persist directory %s: %s", dir, strerror(errno));
  }
  snprintf(persist_image, sizeof(persist_image), "%s/state.img", dir);
  snprintf(persist_new, sizeof(persist_new), "%s/state.img.new", dir);
  if (access(persist_image, F_OK) == 0)
    return VM_PERSIST_EXISTING;
  // A new image is formatted under another name, so that a run killed before it is
  // formatted leaves nothing that later runs would take for an image.
  if (unlink(persist_new) && errno != ENOENT)
    die("can't remove %s: %s", persist_new, strerror(errno));
  int fd = open(persist_new, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
  if (fd < 0 || ftruncate(fd, PERSIST_SIZE))
    die("can't create %s: %s", persist_new, strerror(errno));
  close(fd);
  return VM_PERSIST_NEW;
}

// Removes the socket directories of helpers that are gone: unlocked, and older than any
// helper takes to lock its own.
static void remove_stale_dirs(const char *tmp) {
  DIR *d = opendir(tmp);
  if (!d)
    return;
  struct dirent *e;
  while ((e = readdir(d))) {
    if (strncmp(e->d_name, "sandbox_vm.", 11) != 0)
      continue;
    char dir[PATH_MAX], sock[PATH_MAX];
    snprintf(dir, sizeof(dir), "%s/%s", tmp, e->d_name);
    struct stat st;
    int fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0)
      continue;
    if (fstat(fd, &st) == 0 && st.st_uid == getuid() && time(NULL) - st.st_mtime > 60 &&
        flock(fd, LOCK_EX | LOCK_NB) == 0) {
      snprintf(sock, sizeof(sock), "%s/vm", dir);
      unlink(sock);
      rmdir(dir);
    }
    close(fd);
  }
  closedir(d);
}

static void *map_file(const char *dir, const char *name, size_t *len) {
  char path[PATH_MAX];
  snprintf(path, sizeof(path), "%s/%s", dir, name);
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  struct stat st;
  if (fd < 0 || fstat(fd, &st))
    die("can't open %s: %s", path, strerror(errno));
  void *data = mmap(NULL, st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
  if (data == MAP_FAILED)
    die("can't read %s: %s", path, strerror(errno));
  close(fd);
  *len = st.st_size;
  return data;
}

#define CHECK(call) do { int r_ = (call); if (r_ < 0) die("%s: %s", #call, strerror(-r_)); } while (0)

int main(int argc, char **argv) {
  // First, before there is anything for the terminal's watcher to inherit
  tty = take_terminal();
  // Signals wait in a pipe until the guest can take them, or end the run before that.
  if (pipe(signal_pipe) || pipe(done_pipe))
    die("pipe: %s", strerror(errno));
  for (int k = 0; k < 2; k++) {
    fcntl(signal_pipe[k], F_SETFD, FD_CLOEXEC);
    fcntl(done_pipe[k], F_SETFD, FD_CLOEXEC);
  }
  fcntl(signal_pipe[1], F_SETFL, O_NONBLOCK);
  signal(SIGPIPE, SIG_IGN);
  for (size_t k = 0; k < sizeof(forwarded) / sizeof(*forwarded); k++)
    signal(forwarded[k], on_signal);

  const char *guest = NULL, *persist = NULL, *env[4096];
  struct { const char *tag, *path; bool rw; } shares[256];
  int nenv = 0, nshares = 0, i = 1;
  for (; i < argc && strcmp(argv[i], "--") != 0; i++) {
    const char *opt = argv[i];
    if (strcmp(opt, "--verbose") == 0) {
      verbose = true;
      continue;
    }
    if (i + 1 >= argc)
      die("%s needs a value", opt);
    const char *value = argv[++i];
    if (strcmp(opt, "--guest") == 0) {
      guest = value;
    } else if (strcmp(opt, "--persist") == 0) {
      persist = value;
    } else if (strcmp(opt, "--env") == 0) {
      if (nenv == sizeof(env) / sizeof(*env))
        die("too many variables");
      env[nenv++] = value;
    } else if (strcmp(opt, "--share") == 0 || strcmp(opt, "--rw-share") == 0) {
      const char *eq = strchr(value, '=');
      if (!eq || eq == value || !eq[1])
        die("bad share \"%s\"", value);
      if (nshares == sizeof(shares) / sizeof(*shares))
        die("too many shares");
      shares[nshares].tag = strndup(value, eq - value);
      shares[nshares].path = eq + 1;
      shares[nshares].rw = opt[2] == 'r';
      nshares++;
    } else {
      die("unknown option %s", opt);
    }
  }
  if (!guest || i >= argc)
    die("usage: sandbox_vm --guest DIR [options] -- LAUNCHER_ARGS...");

  // The request: who runs the launcher, the shares as they are now, and the launcher's
  // arguments and environment.
  uint8_t persist_kind = persist ? open_persist(persist) : VM_PERSIST_NONE;
  put_u32(VM_PROTOCOL_VERSION);
  put_u32(getuid());
  put_u32(getgid());
  put_u8(persist_kind);
  put_u8(tty);
  request_size_at = request_len;
  put_u32(0);  // rows and columns, once the VM is up
  int ctx = krun_create_ctx();
  CHECK(ctx);
  uint32_t nshared = 0;
  size_t count_at = request_len;
  put_u32(0);
  for (int k = 0; k < nshares; k++) {
    char real[PATH_MAX];
    struct stat st;
    if (!realpath(shares[k].path, real) || stat(real, &st)) {
      if (errno == ENOENT || errno == ENOTDIR)
        continue;  // the launcher decides whether that is an error
      die("can't share %s: %s", shares[k].path, strerror(errno));
    }
    uint8_t kind = 0;
    const char *dir = real, *name = "";
    if (S_ISDIR(st.st_mode)) {
      kind = shares[k].rw ? VM_SHARE_DIR_RW : VM_SHARE_DIR;
    } else if (S_ISREG(st.st_mode)) {
      kind = shares[k].rw ? VM_SHARE_FILE_RW : VM_SHARE_FILE;
      char *copy = strdup(real);
      dir = strdup(dirname(copy));
      copy = strdup(real);
      name = strdup(basename(copy));
    } else {
      die("can't share %s with the VM: only directories and regular files can be shared", shares[k].path);
    }
    CHECK(krun_add_virtiofs4(ctx, shares[k].tag, dir, 0, kind == VM_SHARE_DIR || kind == VM_SHARE_FILE,
                             KRUN_SEMANTICS_LINUX_SIMPLIFIED));
    put_string(shares[k].tag);
    put_u8(kind);
    put_string(name);
    nshared++;
  }
  memcpy(request + count_at, &nshared, 4);
  put_u32(argc - i - 1);
  for (int k = i + 1; k < argc; k++)
    put_string(argv[k]);
  put_u32(nenv);
  for (int k = 0; k < nenv; k++)
    put_string(env[k]);

  // The guest connects to a socket in a directory of our own, which we lock for as long
  // as we live.  It is gone once the guest has connected, but a helper killed before
  // that leaves it behind, for a later helper to remove.
  const char *tmp = getenv("TMPDIR");
  tmp = tmp && *tmp ? tmp : "/tmp";
  remove_stale_dirs(tmp);
  snprintf(socket_dir, sizeof(socket_dir), "%s/sandbox_vm.XXXXXX", tmp);
  if (!mkdtemp(socket_dir))
    die("can't create a directory in %s: %s", tmp, strerror(errno));
  int dir_fd = open(socket_dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
  if (dir_fd < 0 || flock(dir_fd, LOCK_EX))
    die("can't lock %s: %s", socket_dir, strerror(errno));
  if ((size_t)snprintf(socket_path, sizeof(socket_path), "%s/vm", socket_dir) >= sizeof(socket_path)) {
    socket_path[0] = 0;
    die("the temporary directory %s has too long a path for a socket", socket_dir);
  }
  struct sockaddr_un addr = {.sun_family = AF_UNIX};
  memcpy(addr.sun_path, socket_path, strlen(socket_path) + 1);
  listener = socket(AF_UNIX, SOCK_STREAM, 0);
  if (listener < 0 || bind(listener, (struct sockaddr *)&addr, sizeof(addr)) || listen(listener, 4))
    die("can't listen on %s: %s", socket_path, strerror(errno));
  fcntl(listener, F_SETFD, FD_CLOEXEC);

  atexit(on_exit_guard);

  // All CPUs, and most of the memory: an idle VM only uses what it touches.
  uint64_t memsize = 0;
  size_t size = sizeof(memsize);
  sysctlbyname("hw.memsize", &memsize, &size, NULL, 0);
  long cpus = sysconf(_SC_NPROCESSORS_ONLN);
  int max_cpus = krun_get_max_vcpus();
  if (max_cpus > 0 && cpus > max_cpus)
    cpus = max_cpus;
  // Errors only: its warnings (e.g. about unlinking a symlink on a share) are noise in the
  // command's stderr
  krun_set_log_level(verbose ? KRUN_LOG_LEVEL_ERROR : KRUN_LOG_LEVEL_OFF);
  CHECK(krun_set_vm_config(ctx, cpus, memsize ? memsize / 4 * 3 >> 20 : 2048));

  // The root is virtual: the init, the launcher and mke2fs, and mount points.
  CHECK(krun_disable_implicit_init(ctx));
  CHECK(krun_add_virtiofs4(ctx, KRUN_FS_ROOT_TAG, NULL, 0, true, KRUN_SEMANTICS_LINUX_SIMPLIFIED));
  const char *dirs[] = {"dev", "proc", "sys", "mnt", "tmp"};
  for (size_t k = 0; k < sizeof(dirs) / sizeof(*dirs); k++)
    CHECK(krun_fs_add_overlay_dir(ctx, KRUN_FS_ROOT_TAG, dirs[k], 040755));
  const struct { const char *file, *name; } files[] = {
    {"sandbox_init", "init.krun"}, {"sandbox", "sandbox"}, {"mke2fs", "mke2fs"}};
  for (size_t k = 0; k < sizeof(files) / sizeof(*files); k++) {
    size_t len;
    void *data = map_file(guest, files[k].file, &len);
    CHECK(krun_fs_add_overlay_file(ctx, KRUN_FS_ROOT_TAG, files[k].name, data, len, 0100755, false));
  }

  // The guest's console is for the kernel and the init's own messages.
  CHECK(krun_disable_implicit_console(ctx));
  // Without descriptors, libkrun logs the console, as it does when they aren't terminals:
  // it would make a terminal raw and non-blocking, and leave it so when we exit.
  if (verbose)
    CHECK(krun_add_virtio_console_default(ctx, -1, -1, -1));

  if (persist_kind != VM_PERSIST_NONE)
    CHECK(krun_add_disk2(ctx, "persist", persist_kind == VM_PERSIST_NEW ? persist_new : persist_image,
                         KRUN_DISK_FORMAT_RAW, false));
  CHECK(krun_add_vsock_port(ctx, VM_PORT, socket_path));

  // The guest's init never ends the VM itself: if it fails, the guest kernel resets.
  CHECK(krun_set_reset_exit_code(ctx, 125));

  pthread_t t;
  if (pthread_create(&t, NULL, control, NULL))
    die("can't create a thread");
  CHECK(krun_start_enter(ctx));
  die("the VM didn't start");
}
