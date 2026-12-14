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

Sandbox.jl runs commands in a root filesystem of your choice, with the host paths you
choose mounted in it, without privileges: on Linux it uses user namespaces, and on a Mac
it runs them in a Linux VM (see [macOS](#macos)).  It was built for
[BinaryBuilder.jl](https://github.com/JuliaPackaging/BinaryBuilder.jl), and also runs the
jobs of Julia's CI.

## Basic usage

A `SandboxConfig` says what the sandbox is made of, and `Sandbox.command` turns it and a
command into a `Cmd` that runs the command in it.  That is an ordinary `Cmd`: `run` it,
`read` it, `pipeline` it or `open` it as any other.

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

The sandbox sees an overlay of `rootfs`.  Its changes, and those to `Overlay` mounts, go
to a tmpfs (of `tmpfs_size`, 1G by default) and are gone when the command exits, unless
`persist` names a directory to keep them in.  A later sandbox with the same `persist`
directory sees them again.

```julia
persist = Sandbox.scratch_persist_dir()      # or any directory you choose
Sandbox.probe_persist(persist)               # can it hold the changes of an overlay?
config = SandboxConfig(; rootfs=Sandbox.debian_rootfs(), persist)
run(config, `/bin/sh -c "apt update && apt install -y curl"`)
run(config, `/usr/bin/curl --version`)
Sandbox.remove_persist(persist)
```

Give it a directory of its own: Sandbox.jl creates the directory and what it needs in it,
and only one sandbox at a time may use it.  On Linux, that is overlayfs's directories
(`upper/` and `work/`, with a subdirectory per overlay, and `xattrs`), so the directory
must be on a filesystem that can hold an upper layer (not ZFS, nor another overlayfs, such
as the root of a sandbox).  On macOS, it is a disk image, `state.img`, sparse, of up to
256 GiB, which a first run makes as `state.img.new`.  `Sandbox.remove_persist` removes the
directory, including the work directories that overlayfs makes unreadable.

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

On a Mac with Apple silicon and macOS 14 or later, each command runs in a Linux VM of its
own, through [libkrun](https://github.com/libkrun/libkrun), with the same launcher as on
Linux.  The VM takes about 0.2 s to start, can use all of the Mac's CPUs and three quarters
of its memory, of which it takes what the command uses, and is part of the `Cmd`'s
process: when that process ends, so does the VM.  What differs from Linux:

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
  reach other cgroups.  That they cannot change their own limits either (through a cgroup2
  mount of a cgroup namespace of their own) also needs the host to mount cgroup2 with
  `nsdelegate`, as systemd does.  On hosts without cgroup v2, `/sys/fs/cgroup` is empty.
* The sandboxed processes run in a nested user namespace in which every mount made while
  setting up the sandbox is locked: they cannot be unmounted to reveal what they cover, nor
  made writable.  The exception is `/proc`, which is the sandbox's own; below it is a procfs
  of the launcher's PID namespace in the sandbox, not the host's.  They are root there (unless `uid` says otherwise), own their PID, UTS and
  IPC namespaces, and can create namespaces and mount filesystems of their own, so
  sandboxes can be nested (with a `persist` directory bound in from outside, as the
  sandbox's root can't hold the changes of another overlay).

## Getting more rootfs images

To use more interesting rootfs images, you can either create your own using tools such as
[`debootstrap`](https://wiki.debian.org/Debootstrap) or export one from a docker image.
See the [`contrib`](contrib/) directory for examples of both.

You can also check out the latest releases of the
[`JuliaCI/rootfs-images` repository](https://github.com/JuliaCI/rootfs-images/), which
curates a collection of rootfs images for use in CI workloads.

## Multiarch usage

Sandbox can register `qemu-user-static` interpreters with `binfmt_misc` to run executables
of other architectures, on Linux hosts with the `x86_64`, `aarch64` or `powerpc64le`
architectures.  The target architectures supported are `x86_64`, `i686`, `aarch64`,
`armv7l` and `powerpc64le`.  Note that while `qemu-user-static` is a marvel of modern
engineering, it does still impose some performance penalties, and there may be occasional
bugs that break emulation faithfulness.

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
