# On macOS, the launcher runs in a Linux VM, one per command, which the helper
# `sandbox_vz` (deps/sandbox_vz.m) starts with Virtualization.framework.  The helper shares
# the host directories that the config names with the VM, attaches the persist directory's
# disk image, and passes the launcher's arguments to the VM's init (deps/sandbox_init.c).

# Where the helper and the kernel and initramfs it boots are.  There is no JLL for them:
# `deps/build_local_sandbox.jl` builds them into this scratch space.
vz_dir() = joinpath(@get_scratch!("local_sandbox"), "vz")

# Where the VM's init mounts the share with a given tag, and the persist image's
# directory for the launcher (`VM_PERSIST_DIR` in deps/vm_protocol.h).
const VM_SHARES = "/mnt"
const VM_PERSIST_DIR = "/mnt/persist/state"

# The host paths that `config` names, shared with the VM under tags of their own, and
# writable if a writable bind needs it; and where each path is in the VM.  The framework's
# virtiofs refuses to change the times or mode of a share's root, which `cp -a` into a
# bind does, so a writable bind of a directory shares its parent (but never `/`): the VM,
# though not the sandbox, can then write the directory's siblings.
function vm_shares(config::SandboxConfig)
    paths = String[config.rootfs]
    writable = Set{String}()
    for (_, m) in config.mounts
        if m isa Bind
            push!(paths, m.source)
            m.writable && push!(writable, m.source)
        elseif m isa Overlay
            append!(paths, m.sources)
        end
    end
    unique!(paths)
    shares = Tuple{String,Bool}[]
    vmpaths = Dict{String,String}()
    for path in paths
        share, name = path, ""
        if path in writable && isdir(path)
            parent, base = splitdir(realpath(path))
            parent == "/" || ((share, name) = (parent, base))
        end
        key = (share, path in writable)
        key in shares || push!(shares, key)
        tag = "s$(findfirst(==(key), shares))"
        vmpaths[path] = isempty(name) ? "$(VM_SHARES)/$(tag)" : "$(VM_SHARES)/$(tag)/$(name)"
    end
    args = String[]
    for (i, (share, rw)) in enumerate(shares)
        append!(args, [rw ? "--rw-share" : "--share", "s$(i)=$(share)"])
    end
    return vmpaths, args
end

function vm_command(config::SandboxConfig, cmd::Cmd)
    config.mode == :sudo &&
        throw(ArgumentError("on macOS, the sandbox runs in a VM, without `sudo`: use `mode=:userns`"))
    isempty(multiarch_formats(config.multiarch)) ||
        throw(ArgumentError("on macOS, the sandbox can't run executables for another architecture yet"))
    Sys.ARCH === :aarch64 || error("Sandbox.jl runs on macOS only on Apple silicon")
    isfile(joinpath(vz_dir(), "sandbox_vz")) ||
        error("the VM's helper isn't built: run deps/build_local_sandbox.jl")

    vmpaths, shares = vm_shares(config)
    hostpath(path) = vmpaths[path]
    args, env = launcher_invocation(config, cmd; hostpath,
                                    persist=config.persist === nothing ? nothing : VM_PERSIST_DIR)

    # The sandbox shares the host's network, as on Linux: here through NAT, whose DHCP
    # takes about 0.2 s of the VM's start.
    helper = [joinpath(vz_dir(), "sandbox_vz"), "--guest", vz_dir(), "--network"]
    config.verbose && push!(helper, "--verbose")
    config.persist === nothing || append!(helper, ["--persist", config.persist])
    append!(helper, shares)
    for var in env
        append!(helper, ["--env", var])
    end
    push!(helper, "--")
    append!(helper, args)
    return host_command(helper, String[], cmd)
end
