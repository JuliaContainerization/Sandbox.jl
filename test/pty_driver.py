# Runs a command on a new pseudo-terminal, as a terminal emulator would, and plays a
# script of steps against it, one per line:
#
#   env NAME=VALUE   a variable of the command's environment, which is only these (macOS
#                    keeps DYLD_* variables from reaching this script through its own)
#   size ROWS COLS   the terminal's size, before the command starts
#   expect REGEX     wait until the output since the last match matches
#   send TEXT        type TEXT, with escapes such as \r and \x03
#   resize ROWS COLS change the terminal's size
#   sleep SECONDS
#   stop             stop the command with SIGTSTP, note whether the terminal is back in
#                    the mode it had, continue it, and note whether it is raw again
#   signal N         send signal N to the command
#   killpg N         send signal N to the command's process group, as a shell does to a job
#
#   python3 pty_driver.py SCRIPT COMMAND...
#
# Prints `status=` the command's exit code (or minus the signal that killed it),
# `restored=` whether it left the terminal in the mode it had, `stopped=` whether that was
# so while it was stopped and the terminal raw again after, `error=` the first step that
# failed, then a line `---` and the output.
import codecs, fcntl, os, re, select, signal, struct, sys, termios, time

TIMEOUT = 60
steps = [(line.rstrip("\n").split(" ", 1) + [""])[:2] for line in open(sys.argv[1]) if line.strip()]

# The terminal's mode, but for the flag that macOS sets when a terminal turns canonical
def mode(fd):
    attrs = termios.tcgetattr(fd)
    attrs[3] &= ~getattr(termios, "PENDIN", 0)
    return attrs

def set_size(fd, rows, cols):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", int(rows), int(cols), 0, 0))

env = dict(arg.split("=", 1) for kind, arg in steps if kind == "env")
steps = [step for step in steps if step[0] != "env"]

# We lead the terminal's session, as a shell does, and the command runs in the
# foreground: macOS revokes a terminal whose session leader exits, and we look at its
# mode after the command has ended.
os.setsid()
master, slave = os.openpty()
fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
if steps and steps[0][0] == "size":
    set_size(slave, *steps.pop(0)[1].split())
before = mode(slave)
signal.signal(signal.SIGTTOU, signal.SIG_IGN)
pid = os.fork()
if pid == 0:
    os.setpgid(0, 0)
    os.tcsetpgrp(slave, os.getpid())
    signal.signal(signal.SIGTTOU, signal.SIG_DFL)
    os.close(master)
    for fd in (0, 1, 2):
        os.dup2(slave, fd)
    os.execve(sys.argv[2], sys.argv[2:], env)
try:
    os.setpgid(pid, pid)
    os.tcsetpgrp(slave, pid)
except OSError:
    pass  # the child did it, and may have exec'd already

output = bytearray()
def pump(timeout):
    r, _, _ = select.select([master], [], [], timeout)
    if r:
        try:
            data = os.read(master, 65536)
        except OSError:
            return False
        output.extend(data)
        return bool(data)
    return False

def drain():
    while pump(0):
        pass

# Waits until `done()`, for up to `timeout` seconds
def wait_for(done, timeout=TIMEOUT):
    deadline = time.time() + timeout
    while not done():
        if time.time() > deadline:
            return False
        pump(0.05)
    return True

status, stopped, error, pos = None, "-", "-", 0
def reap(flags=os.WNOHANG):
    global status
    if status is None:
        p, st = os.waitpid(pid, flags)
        if p and not os.WIFSTOPPED(st):
            status = os.WEXITSTATUS(st) if os.WIFEXITED(st) else -os.WTERMSIG(st)

for kind, arg in steps:
    if kind == "expect":
        deadline = time.time() + TIMEOUT
        while True:
            m = re.compile(arg.encode()).search(output, pos)
            if m:
                pos = m.end()
                break
            reap()
            if time.time() > deadline or status is not None:
                drain()
                if not re.compile(arg.encode()).search(output, pos):
                    error = f"expect {arg}"
                    break
                continue
            pump(0.1)
    elif kind == "send":
        os.write(master, codecs.decode(arg, "unicode_escape").encode("latin-1"))
    elif kind == "resize":
        set_size(slave, *arg.split())
    elif kind == "sleep":
        end = time.time() + float(arg)
        while time.time() < end:
            pump(0.05)
    elif kind == "stop":
        os.kill(pid, signal.SIGTSTP)
        st = [0]
        def is_stopped():
            p, st[0] = os.waitpid(pid, os.WNOHANG | os.WUNTRACED)
            return p != 0 and os.WIFSTOPPED(st[0])
        cooked = wait_for(is_stopped) and mode(slave) == before
        os.kill(pid, signal.SIGCONT)
        stopped = int(cooked and wait_for(lambda: not mode(slave)[3] & termios.ICANON, 10))
    elif kind == "signal":
        os.kill(pid, int(arg))
    elif kind == "killpg":
        os.killpg(pid, int(arg))
    if error != "-":
        break

# The output is all there once the command has ended; we hold the terminal open.
deadline = time.time() + TIMEOUT
while status is None and time.time() < deadline:
    pump(0.1)
    reap()
if status is None:
    os.kill(pid, signal.SIGKILL)
    reap(0)
    error = "timeout" if error == "-" else error
drain()
# A helper that was killed leaves restoring the terminal to another process
restored = int(wait_for(lambda: mode(slave) == before, 5))
sys.stdout.write(f"status={status} restored={restored} stopped={stopped} error={error}\n---\n")
sys.stdout.flush()
sys.stdout.buffer.write(output)
