// The macOS helper of Sandbox.jl: runs the Linux launcher in a VM of Virtualization.framework,
// one VM per command.  It boots the VM from a kernel and an initramfs that holds
// `sandbox_init`, the launcher and mke2fs, shares the host directories the launcher needs,
// attaches the persist image, sends the request (see `vm_protocol.h`), relays the standard
// streams and the signals it gets, and ends as the command ended: with its exit code, or
// killed by the same signal.  If the VM ends without a status, it exits with 125.
//
//   sandbox_vz --guest DIR [--verbose] [--network] [--persist DIR] [--share TAG=PATH]...
//              [--rw-share TAG=PATH]... [--env NAME=VALUE]... -- LAUNCHER_ARGS...
//
// DIR holds the guest's kernel `Image` and its `initramfs`.  The guest mounts a share at
// /mnt/TAG; a PATH that is a file is shared through its directory and appears as that
// file, and a PATH that doesn't exist is left out.  With `--network`, the VM gets a NAT
// interface (macOS's `VZNATNetworkDeviceAttachment`); without, only loopback.
//
// Creating a VM takes the `com.apple.security.virtualization` entitlement.
#import <Foundation/Foundation.h>
#import <Virtualization/Virtualization.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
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
#include <sys/stat.h>
#include <sys/sysctl.h>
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
static int signal_pipe[2] = {-1, -1};
// The framework's queue passes the guest's connections through here, as file descriptors.
static int conn_pipe[2] = {-1, -1};
static char persist_new[PATH_MAX], persist_image[PATH_MAX];
static int persist_dir_fd = -1;
// The signals we passed on: a command they killed was cancelled.
static bool forwarded_signals[NSIG];
// The output streams' threads write a byte here when they are done.
static int done_pipe[2] = {-1, -1};

// The request, as the guest reads it.
static char *request;
static size_t request_len, request_cap;

static void die(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  fprintf(stderr, "sandbox: ");
  vfprintf(stderr, fmt, ap);
  fprintf(stderr, "\n");
  va_end(ap);
  _exit(125);
}

// Ends this process as the command ended: by its signal, with the default action.
static void die_by(int sig) {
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
      uint32_t len = n > 0 ? n : 0;
      if (write_all(s->conn, &len, 4) || write_all(s->conn, buf, len) || len == 0)
        return NULL;
    }
  }
  // Output: whatever happens to our reader, read everything the guest sends, which the
  // guest only sends as far as we gave it credit for.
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

// The guest's console, copied to our stderr with blocking writes: given stderr itself, the
// framework makes it non-blocking, and the relay of the command's stderr then fails.
static void *copy_console(void *arg) {
  int fd = (int)(intptr_t)arg;
  char buf[4096];
  bool writing = true;
  for (;;) {
    ssize_t n = read(fd, buf, sizeof(buf));
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0)
      return NULL;
    // without a reader, the console is still drained
    if (writing && write_all(2, buf, n))
      writing = false;
  }
}

// How long the VM may take to boot and connect.
#define BOOT_TIMEOUT 60

static int accept_stream(char *kind, time_t deadline) {
  for (;;) {
    struct pollfd p[2] = {{signal_pipe[0], POLLIN, 0}, {conn_pipe[0], POLLIN, 0}};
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
      int conn;
      if (read_all(conn_pipe[0], &conn, sizeof(conn)))
        die("lost the VM");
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
  ctl = conns[0];
  if (send_message(VM_MSG_REQUEST, request, request_len))
    die("lost the VM");
  struct stream streams[3] = {{.fd = 0, .conn = conns[1], .kind = VM_STREAM_STDIN},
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
      if (read(signal_pipe[0], &sig, 1) == 1 && signal_name(sig)) {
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
        if (w[0].revents)
          break;
        char b;
        if (w[1].revents && read(done_pipe[0], &b, 1) == 1)
          ended++;
      }
      if (ended == 2 && !(streams[1].complete && streams[2].complete))
        die("lost some of the command's output");
      if (sig)
        die_by(sig);
      if (message)
        fprintf(stderr, "sandbox: %s\n", message);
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

// Ends the run with the VM: it never stops on its own once it has sent a status.
@interface Delegate : NSObject <VZVirtualMachineDelegate, VZVirtioSocketListenerDelegate>
@end
@implementation Delegate {
  NSMutableArray *connections;
}
- (void)guestDidStopVirtualMachine:(VZVirtualMachine *)vm {
  die("the VM ended without a status");
}
- (void)virtualMachine:(VZVirtualMachine *)vm didStopWithError:(NSError *)error {
  die("the VM failed: %s", error.localizedDescription.UTF8String);
}
- (BOOL)listener:(VZVirtioSocketListener *)listener
    shouldAcceptNewConnection:(VZVirtioSocketConnection *)connection
             fromSocketDevice:(VZVirtioSocketDevice *)device {
  // The guest opens the four streams once.  A connection closes when its object goes, so
  // they stay with us, and the control thread gets descriptors of its own.
  if (!connections)
    connections = [NSMutableArray array];
  if (connections.count == 4)
    return NO;
  int fd = dup(connection.fileDescriptor);
  int flags = fd < 0 ? -1 : fcntl(fd, F_GETFL);
  if (flags < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) || fcntl(fd, F_SETFL, flags & ~O_NONBLOCK))
    die("can't take a connection: %s", strerror(errno));
  [connections addObject:connection];
  if (write_all(conn_pipe[1], &fd, sizeof(fd)))
    die("can't pass on a connection: %s", strerror(errno));
  return YES;
}
@end

// The framework locks a disk image while its VM runs, and a VM ends after the helper that
// started it: wait until the VM of an earlier run with this persist image is gone.
static void wait_for_image(void) {
  int fd = open(persist_image, O_RDONLY | O_CLOEXEC);
  if (fd < 0)
    die("can't open %s: %s", persist_image, strerror(errno));
  for (int tries = 0; flock(fd, LOCK_EX | LOCK_NB); tries++) {
    if (errno != EWOULDBLOCK)
      die("can't lock %s: %s", persist_image, strerror(errno));
    if (tries == 1000)
      die("the persist image %s is still in use by a VM", persist_image);
    // The command hasn't started: a signal ends the run here.
    struct pollfd p = {signal_pipe[0], POLLIN, 0};
    unsigned char sig;
    if (poll(&p, 1, 10) > 0 && read(signal_pipe[0], &sig, 1) == 1)
      die_by(sig);
  }
  close(fd);
}

// The NAT's DHCP server (bootpd) leases an address to each MAC address for an hour, from a
// pool of about 250: a new MAC address for each VM would use them all up.  So the VMs of
// a user take their MAC addresses from a pool of their own, one per VM that is running,
// held with a lock in the user's temporary directory for as long as this process lives.
static VZMACAddress *mac_address(void) {
  char tmp[PATH_MAX];
  if (!confstr(_CS_DARWIN_USER_TEMP_DIR, tmp, sizeof(tmp)))
    die("no temporary directory: %s", strerror(errno));
  uid_t uid = getuid();
  for (int n = 0; n < 256; n++) {
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/sandbox_vz.mac%d", tmp, n);
    int fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0)
      die("can't open %s: %s", path, strerror(errno));
    if (flock(fd, LOCK_EX | LOCK_NB) == 0) {
      // locally administered, unicast
      NSString *mac = [NSString stringWithFormat:@"02:53:%02x:%02x:%02x:%02x",
                       (uid >> 16) & 0xff, (uid >> 8) & 0xff, uid & 0xff, n];
      return [[VZMACAddress alloc] initWithString:mac];
    }
    close(fd);
  }
  die("too many VMs with a network");
  return nil;
}

static NSURL *guest_file(const char *dir, const char *name) {
  char path[PATH_MAX];
  snprintf(path, sizeof(path), "%s/%s", dir, name);
  if (access(path, R_OK))
    die("can't read %s: %s", path, strerror(errno));
  return [NSURL fileURLWithPath:@(path)];
}

int main(int argc, char **argv) {
  @autoreleasepool {
  // Signals wait in a pipe until the guest can take them, or end the run before that.
  if (pipe(signal_pipe) || pipe(done_pipe) || pipe(conn_pipe))
    die("pipe: %s", strerror(errno));
  for (int k = 0; k < 2; k++) {
    fcntl(signal_pipe[k], F_SETFD, FD_CLOEXEC);
    fcntl(done_pipe[k], F_SETFD, FD_CLOEXEC);
    fcntl(conn_pipe[k], F_SETFD, FD_CLOEXEC);
  }
  fcntl(signal_pipe[1], F_SETFL, O_NONBLOCK);
  signal(SIGPIPE, SIG_IGN);
  for (size_t k = 0; k < sizeof(forwarded) / sizeof(*forwarded); k++)
    signal(forwarded[k], on_signal);

  const char *guest = NULL, *persist = NULL, *env[4096];
  struct { const char *tag, *path; bool rw; } shares[256];
  bool network = false;
  int nenv = 0, nshares = 0, i = 1;
  for (; i < argc && strcmp(argv[i], "--") != 0; i++) {
    const char *opt = argv[i];
    if (strcmp(opt, "--verbose") == 0) {
      verbose = true;
      continue;
    }
    if (strcmp(opt, "--network") == 0) {
      network = true;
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
    die("usage: sandbox_vz --guest DIR [options] -- LAUNCHER_ARGS...");

  VZVirtualMachineConfiguration *config = [[VZVirtualMachineConfiguration alloc] init];

  // The request: who runs the launcher, the shares as they are now, and the launcher's
  // arguments and environment.
  uint8_t persist_kind = persist ? open_persist(persist) : VM_PERSIST_NONE;
  put_u32(VM_PROTOCOL_VERSION);
  put_u32(getuid());
  put_u32(getgid());
  put_u8(persist_kind);
  NSMutableArray *filesystems = [NSMutableArray array];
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
    // One device per share, as each is read-only or not as a whole.
    NSError *error = nil;
    NSString *tag = @(shares[k].tag);
    if (![VZVirtioFileSystemDeviceConfiguration validateTag:tag error:&error])
      die("bad share \"%s\": %s", shares[k].tag, error.localizedDescription.UTF8String);
    VZSharedDirectory *shared = [[VZSharedDirectory alloc]
        initWithURL:[NSURL fileURLWithPath:@(dir) isDirectory:YES]
           readOnly:kind == VM_SHARE_DIR || kind == VM_SHARE_FILE];
    VZVirtioFileSystemDeviceConfiguration *fs = [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:tag];
    fs.share = [[VZSingleDirectoryShare alloc] initWithDirectory:shared];
    [filesystems addObject:fs];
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
  config.directorySharingDevices = filesystems;

  // All CPUs, and most of the memory: an idle VM only uses what it touches.
  uint64_t memsize = 0;
  size_t size = sizeof(memsize);
  sysctlbyname("hw.memsize", &memsize, &size, NULL, 0);
  uint64_t memory = memsize ? memsize / 4 * 3 : 2048ull << 20;
  memory = MIN(memory, VZVirtualMachineConfiguration.maximumAllowedMemorySize) & ~((1ull << 20) - 1);
  config.memorySize = MAX(memory, VZVirtualMachineConfiguration.minimumAllowedMemorySize);
  config.CPUCount = MIN((NSUInteger)sysconf(_SC_NPROCESSORS_ONLN), VZVirtualMachineConfiguration.maximumAllowedCPUCount);

  // The initramfs's init loads the kernel's modules and starts `sandbox_init`.  The guest's
  // init never stops the VM itself: if it fails, the kernel panics or resets.
  VZLinuxBootLoader *boot = [[VZLinuxBootLoader alloc] initWithKernelURL:guest_file(guest, "Image")];
  boot.initialRamdiskURL = guest_file(guest, "initramfs");
  boot.commandLine = [NSString stringWithFormat:@"console=hvc0 rdinit=/init panic=-1%s%s",
                      verbose ? "" : " quiet", network ? " sandbox.network" : ""];
  config.bootLoader = boot;

  // The guest's console is for the kernel and the init's own messages.
  if (verbose) {
    VZVirtioConsoleDeviceSerialPortConfiguration *console = [[VZVirtioConsoleDeviceSerialPortConfiguration alloc] init];
    int console_pipe[2];
    pthread_t t;
    if (pipe(console_pipe) || pthread_create(&t, NULL, copy_console, (void *)(intptr_t)console_pipe[0]))
      die("can't set up the console: %s", strerror(errno));
    fcntl(console_pipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(console_pipe[1], F_SETFD, FD_CLOEXEC);
    console.attachment = [[VZFileHandleSerialPortAttachment alloc]
        initWithFileHandleForReading:nil
                fileHandleForWriting:[[NSFileHandle alloc] initWithFileDescriptor:console_pipe[1] closeOnDealloc:NO]];
    config.serialPorts = @[console];
  }

  // Without a source of entropy, the guest's getrandom() blocks for a second or so after
  // boot, which mke2fs calls.
  config.entropyDevices = @[[[VZVirtioEntropyDeviceConfiguration alloc] init]];

  if (persist_kind == VM_PERSIST_EXISTING)
    wait_for_image();
  if (persist_kind != VM_PERSIST_NONE) {
    // The image is durable once the guest has synced it: a flush reaches the disk.
    NSError *error = nil;
    const char *image = persist_kind == VM_PERSIST_NEW ? persist_new : persist_image;
    VZDiskImageStorageDeviceAttachment *disk = [[VZDiskImageStorageDeviceAttachment alloc]
        initWithURL:[NSURL fileURLWithPath:@(image)]
           readOnly:NO
        cachingMode:VZDiskImageCachingModeAutomatic
synchronizationMode:VZDiskImageSynchronizationModeFull
              error:&error];
    if (!disk)
      die("can't attach %s: %s", image, error.localizedDescription.UTF8String);
    config.storageDevices = @[[[VZVirtioBlockDeviceConfiguration alloc] initWithAttachment:disk]];
  }

  if (network) {
    VZVirtioNetworkDeviceConfiguration *nic = [[VZVirtioNetworkDeviceConfiguration alloc] init];
    nic.attachment = [[VZNATNetworkDeviceAttachment alloc] init];
    nic.MACAddress = mac_address();
    config.networkDevices = @[nic];
  }
  config.socketDevices = @[[[VZVirtioSocketDeviceConfiguration alloc] init]];

  NSError *error = nil;
  if (![config validateWithError:&error])
    die("can't configure the VM: %s", error.localizedDescription.UTF8String);

  pthread_t t;
  if (pthread_create(&t, NULL, control, NULL))
    die("can't create a thread");

  // The VM lives on a queue of its own, and ends when this process does.
  static Delegate *delegate;
  static VZVirtualMachine *vm;
  static VZVirtioSocketListener *listener;
  delegate = [[Delegate alloc] init];
  dispatch_queue_t queue = dispatch_queue_create("sandbox_vz", DISPATCH_QUEUE_SERIAL);
  dispatch_async(queue, ^{
    vm = [[VZVirtualMachine alloc] initWithConfiguration:config queue:queue];
    vm.delegate = delegate;
    listener = [[VZVirtioSocketListener alloc] init];
    listener.delegate = delegate;
    [(VZVirtioSocketDevice *)vm.socketDevices[0] setSocketListener:listener forPort:VM_PORT];
    [vm startWithCompletionHandler:^(NSError *e) {
      if (e)
        die("can't start the VM: %s", e.localizedDescription.UTF8String);
    }];
  });
  dispatch_main();
  }
}
