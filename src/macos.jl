# On macOS, the launcher runs in a Linux VM, one per command, which the helper
# `sandbox_vm` (deps/sandbox_vm.c) starts with libkrun.  The helper shares the host
# directories that the config names with the VM, attaches the persist directory's disk
# image, and passes the launcher's arguments to the VM's init (deps/sandbox_init.c).

# Where the VM's init mounts the share with a given tag, and the persist image's
# directory for the launcher (`VM_PERSIST_DIR` in deps/vm_protocol.h).
const VM_SHARES = "/mnt"
const VM_PERSIST_DIR = "/mnt/persist/state"

# The host paths that `config` names, each shared with the VM under a tag of its own, and
# writable if a writable bind needs it.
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
    tags = Dict(path => "s$(i)" for (i, path) in enumerate(paths))
    args = String[]
    for path in paths
        append!(args, [path in writable ? "--rw-share" : "--share", "$(tags[path])=$(path)"])
    end
    return tags, args
end

function vm_command(config::SandboxConfig, cmd::Cmd)
    config.mode == :sudo &&
        throw(ArgumentError("on macOS, the sandbox runs in a VM, without `sudo`: use `mode=:userns`"))
    isempty(multiarch_formats(config.multiarch)) ||
        throw(ArgumentError("on macOS, the sandbox can't run executables for another architecture yet"))
    SandboxVM_jll.is_available() ||
        error("Sandbox.jl runs on macOS only on Apple silicon")

    tags, shares = vm_shares(config)
    hostpath(path) = "$(VM_SHARES)/$(tags[path])"
    args, env = launcher_invocation(config, cmd; hostpath,
                                    persist=config.persist === nothing ? nothing : VM_PERSIST_DIR)

    helper = [SandboxVM_jll.sandbox_vm_path, "--guest", SandboxVM_jll.guest]
    config.verbose && push!(helper, "--verbose")
    config.persist === nothing || append!(helper, ["--persist", config.persist])
    append!(helper, shares)
    for var in env
        append!(helper, ["--env", var])
    end
    push!(helper, "--")
    append!(helper, args)
    # The helper's own environment: where libkrun is, and where to put its socket.
    helper_env = ["DYLD_FALLBACK_LIBRARY_PATH=$(SandboxVM_jll.LIBPATH[])", "TMPDIR=$(tempdir())"]
    return host_command(helper, helper_env, cmd)
end
