# Sandbox.jl

[![Stable][docs-stable-img]][docs-stable-url]
[![Dev][docs-dev-img]][docs-dev-url]
[![Build Status][ci-img]][ci-url]
[![Coverage][codecov-img]][codecov-url]

[docs-stable-img]: https://img.shields.io/badge/docs-stable-blue.svg
[docs-stable-url]: https://juliacontainerization.github.io/Sandbox.jl/stable
[docs-dev-img]: https://img.shields.io/badge/docs-dev-blue.svg
[docs-dev-url]: https://juliacontainerization.github.io/Sandbox.jl/dev
[ci-img]: https://github.com/JuliaContainerization/Sandbox.jl/actions/workflows/ci.yml/badge.svg?branch=main
[ci-url]: https://github.com/JuliaContainerization/Sandbox.jl/actions/workflows/ci.yml
[codecov-img]: https://codecov.io/gh/JuliaContainerization/Sandbox.jl/branch/main/graph/badge.svg
[codecov-url]: https://codecov.io/gh/JuliaContainerization/Sandbox.jl

> The cultured host's toolkit for ill-mannered Linux guests.

Sandbox.jl runs Linux commands in a root filesystem you choose. It uses user namespaces
on Linux and a [Linux VM](#macos) on Apple silicon. Both run without root privileges.
Sandbox.jl was built for [BinaryBuilder.jl](https://github.com/JuliaPackaging/BinaryBuilder.jl)
and also runs Julia CI jobs.

## Basic usage

`SandboxConfig` describes the filesystem, environment and user. Pass it to
`Sandbox.command` to get an ordinary Julia `Cmd` for `run`, `read`, `pipeline` or `open`.
Give the executable's path inside the sandbox. The launcher doesn't search `PATH`.

```julia
using Sandbox

config = SandboxConfig(; rootfs=Sandbox.debian_rootfs(),
                       mounts=["/work" => Bind(pwd(); writable=true)],
                       env=Dict("PATH" => "/usr/bin:/bin"), cwd="/work")

run(config, `/bin/bash -l`)                                  # interactive
read(Sandbox.command(config, `/bin/uname -a`), String)       # capture output
run(pipeline(Sandbox.command(config, `/bin/ls`); stdout="listing.txt"))
```

`run(config, cmd)` is `run(Sandbox.command(config, cmd))`, after registering the
interpreters for `multiarch` (see below).  `Sandbox.command` itself has no side effects.

The command exits as it would outside, or with 125 when the sandbox could not be set up,
126 when the command could not be executed, and 127 when it was not found.

## Mounts

`mounts` are `destination => mount` pairs, mounted in order (a dictionary is mounted
parents first):

* `Bind(source; writable=false, devices=false, optional=false)`: a host file or
  directory, read-only unless `writable`. Setuid bits never take effect. On Linux,
  `devices=true` allows opening device nodes, even for writing on a read-only mount.
  Bind just the nodes you need, e.g. `"/dev/kvm" => Bind("/dev/kvm"; devices=true)`.
  An `optional` source may be missing.
* `Overlay(source; readonly=false)`: a host directory, whose changes go to the persist
  directory (or nowhere, see below) instead of `source`.  With `readonly`, an overlay
  shows what an earlier overlay at the same destination persisted.  Given a list of
  directories, topmost first, a file in one hides the same file in the ones after it.
* `Tmpfs(; size=nothing, mode=0o755)`: a fresh tmpfs.
* `Symlink(target)`: a symbolic link.

Sandbox sets up `Sandbox.default_mounts()` first. The sandbox gets a fresh `/dev`
with `null`, `zero`, `random`, `urandom`, pseudo-terminals and `/dev/shm`, plus `full`
and `tty` where available. It also gets read-only views of the host's `/sys` and
its own cgroup at `/sys/fs/cgroup`. A mount at or above a default's destination
replaces it, e.g. `"/dev/shm" => Tmpfs(size="8G", mode=0o1777)`. Set `defaults=false`
to omit them all.
`/proc` is always the procfs of the sandbox's PID namespace.

## Persistence

By default, changes to `rootfs` and `Overlay` mounts share a temporary filesystem
(`tmpfs_size`, default `"1G"`) and disappear when the command exits. To keep them across
commands, give the sandbox a dedicated `persist` directory. Only one command can use
it at a time. Writes to writable binds always go straight to the host.

```julia
persist = Sandbox.scratch_persist_dir()
try
    saved = SandboxConfig(; rootfs=Sandbox.debian_rootfs(), persist)
    run(saved, `/bin/sh -c "echo hello > /message"`)
    read(Sandbox.command(saved, `/bin/cat /message`), String)  # "hello\n"
finally
    Sandbox.remove_persist(persist)
end
```

The launcher creates the directory if needed. Leave its contents to Sandbox.jl.
On Linux, the filesystem must support overlayfs upper layers. Check a prospective
parent directory with `Sandbox.probe_persist(parent)`. On macOS, the directory holds a
sparse disk image that can grow to 256 GiB.

## Privileges

`mode=:userns`, the default, sets up the sandbox in a user namespace, as the calling
user.  Where the kernel doesn't allow mounting an overlay in a user namespace (before
Linux 5.11, unless the distribution patched it in), `mode=:sudo` mounts as root through
`sudo` instead; the command still runs as the calling user, without its supplementary
groups.  Sandbox.jl never escalates on its own.

### Ubuntu and AppArmor

Since 23.10, Ubuntu uses AppArmor to prevent unprivileged processes from creating user
namespaces.  To lift the restriction, run the following (it uses `sudo`, and persists the
setting in `/etc/sysctl.d`):

```julia
using Sandbox
Sandbox.disable_apparmor_userns_restrictions()
```

## macOS

On Apple silicon with macOS 14 or later, [libkrun](https://github.com/libkrun/libkrun)
starts a Linux VM for each command. The VM runs the same launcher as Linux, starts in
about 0.2 s, and exits with the helper process. It can use all CPUs and up to three
quarters of the Mac's memory.

* The host paths in a config are shared with the VM.  A bind is as case-insensitive as
  the volume it is on, which on macOS it usually is; what an overlay adds is
  case-sensitive.  Every file operation on a shared path is a round trip to macOS, so
  reading large trees from the host (a rootfs, the lower layers of overlays) is slower
  than on Linux.  A bind of a single file shares its directory with the VM: the sandbox
  sees only the file, but the VM, whose kernel and init are Sandbox.jl's, could reach the
  rest of the directory.
* A persist directory holds a disk image (see [Persistence](#persistence)).  Killing the
  `Cmd`'s process with `SIGKILL` is a power loss for the VM: the image may lose what the
  run wrote last.
* Only the standard streams reach the command, not other file descriptors.  When all
  three are the same terminal, as with ``run(config, `/bin/bash -l`)`` from one, the
  command gets a terminal of the same size in the VM, as with `docker run -t`, and keys
  such as Ctrl-C go to the command rather than to Julia.  As with Docker, a `SIGKILL`
  leaves that terminal raw (`reset` restores it).  Otherwise the streams are pipes, and
  stdin may be read ahead of what the command reads.
* A bind of a host device node or socket is an error.  The defaults, such as `/dev/null`,
  are the VM's.
* `/sys`, the cgroups and the network namespace that the sandbox shares are the VM's, not
  macOS's (see [What the sandbox isolates](#what-the-sandbox-isolates)).  Connections from
  the sandbox are made by macOS, as the user, so raw sockets, such as ping's, don't work.
* A command killed by a signal that macOS doesn't have, such as `SIGPWR` or a real-time
  signal, ends with exit code 128 plus the signal's Linux number, as a shell reports it.
* `mode=:sudo` isn't supported, nor are `multiarch` platforms other than aarch64: there is
  no emulation, so an x86_64 rootfs doesn't run.

## What the sandbox isolates

A sandbox gets its own PID, mount, user, UTS (hostname), IPC and cgroup namespaces; it shares
the host's network.  Inside it:

* `/proc` is a fresh procfs that shows only the sandbox's processes, and `/dev` and
  `/dev/shm` are fresh tmpfs instead of the host's.
* `/sys` is the host's, read-only.  `/sys/fs/cgroup` shows only the cgroup the sandbox was
  started in (and its children), read-only, so programs can read their own limits but not
  reach other cgroups. To prevent changes to limits through a new cgroup namespace,
  the host must mount cgroup2 with `nsdelegate`, as systemd does. Without cgroup v2,
  `/sys/fs/cgroup` is empty.
* The kernel locks the setup mounts when the launcher enters a nested user namespace.
  Processes cannot remove those mounts or make read-only mounts writable. They can
  unmount their own `/proc`, revealing the launcher's PID namespace.
* Commands run as root by default inside the sandbox. They can create namespaces and
  mount filesystems. To nest sandboxes with persistence, bind a writable directory from
  outside for the inner sandbox's changes.

## Getting more rootfs images

Build a rootfs with [`debootstrap`](https://wiki.debian.org/Debootstrap) or export a
Docker image. See [`contrib`](contrib/) for examples.

You can also check out the latest releases of the
[`JuliaCI/rootfs-images` repository](https://github.com/JuliaCI/rootfs-images/), which
curates a collection of rootfs images for use in CI workloads.

## Multiarch usage

Sandbox can register `qemu-user-static` interpreters with `binfmt_misc` to run executables
of other architectures, on Linux hosts with the `x86_64`, `aarch64` or `powerpc64le`
architectures.  The target architectures supported are `x86_64`, `i686`, `aarch64`,
`armv7l` and `powerpc64le`. Emulation can be slower than native execution and some programs
behave differently under QEMU.

For example, to run an aarch64 (ARM v8) shell:

```julia
using Base.BinaryPlatforms, Sandbox

aarch64 = Platform("aarch64", "linux")
config = SandboxConfig(; rootfs=Sandbox.debian_rootfs(; platform=aarch64), multiarch=[aarch64])

# `run` registers the interpreter (with `sudo`) if needed; before `Sandbox.command`,
# call `Sandbox.register_multiarch(config)`.
run(config, `/bin/bash -l`)
```

## Upgrading from Sandbox.jl 2

See [NEWS.md](NEWS.md).
