# Decides whether CI should test the binaries from the JLLs, or build them from `deps/`: a
# JLL is only built after a change to its sources is merged, so until then, the change can
# only be tested with a local build.  Like LLVM.jl's `deps/build_ci.jl`, this compares the
# date of the last commit to the sources with that of the JLL's tag.

# What UserNSSandbox_jll builds: the launcher, and the init of the macOS VM
const LAUNCHER_SOURCES = ["userns_*.c", "userns_*.h", "sandbox_init.c", "vm_protocol.h", "Makefile"]

# What SandboxVM_jll builds: the macOS helper
const HELPER_SOURCES = ["sandbox_vm.c", "sandbox_vm.entitlements", "vm_protocol.h", "Makefile"]

"""
    sources_changed_since(jll_name, jll_version, sources) -> Bool

Whether `sources` in `deps/` changed after the JLL `jll_name` (e.g. `"UserNSSandbox"`) at
`jll_version` was built, and true if that can't be determined because this is not a git
checkout.
"""
function sources_changed_since(jll_name::String, jll_version::VersionNumber, sources)
    git = Sys.which("git")
    if git === nothing || !success(`$(git) -C $(@__DIR__) rev-parse --git-dir`)
        @warn("Sandbox.jl is not a git checkout, so the launcher is built from source")
        return true
    end

    sources_date = parse(Int, readchomp(`$(git) -C $(@__DIR__) log -1 --format=%ct -- $(sources)`))
    @info("Last change to what $(jll_name)_jll builds: $(Libc.strftime("%F %T", sources_date))")

    tag = "$(jll_name)-v$(jll_version)"
    jll_date = mktempdir() do dir
        run(`$(git) clone -q --bare --filter=blob:none https://github.com/JuliaBinaryWrappers/$(jll_name)_jll.jl $(dir)`)
        date = readchomp(`$(git) -C $(dir) for-each-ref "--format=%(creatordate:unix)" refs/tags/$(tag)`)
        isempty(date) && error("$(jll_name)_jll has no tag $(tag)")
        parse(Int, date)
    end
    @info("$(jll_name)_jll $(jll_version) was tagged on $(Libc.strftime("%F %T", jll_date))")

    return sources_date > jll_date
end
