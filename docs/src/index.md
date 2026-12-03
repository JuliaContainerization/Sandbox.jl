# Sandbox.jl

[`Sandbox.jl`](https://github.com/JuliaContainerization/Sandbox.jl) runs commands in a
root filesystem of your choice, with the host paths you choose mounted in it: on Linux,
with user namespaces, and on macOS, in a Linux VM.  See the README for an introduction,
and for what differs on macOS.

Paths on the host, such as a config's `rootfs` and `persist` and the sources of binds and
overlays, are in the host's syntax.  Paths in the sandbox, such as mount destinations, the
working directory and symlink targets, are Linux paths.  The contents of a `persist`
directory are specific to the platform: create it, pass it to sandboxes one at a time, and
remove it with `Sandbox.remove_persist`.

```@docs
SandboxConfig
Sandbox.command
run(::SandboxConfig, ::Cmd)
```

## Mounts

```@docs
Bind
Overlay
Tmpfs
Symlink
Sandbox.Devpts
Sandbox.CgroupView
Sandbox.default_mounts
```

## Persistence

```@docs
Sandbox.scratch_persist_dir
Sandbox.probe_persist
Sandbox.remove_persist
```

## Other architectures

```@docs
Sandbox.register_multiarch
```

## Utilities

```@docs
Sandbox.debian_rootfs
Sandbox.multiarch_rootfs
Sandbox.getuid
Sandbox.getgid
Sandbox.disable_apparmor_userns_restrictions
```
