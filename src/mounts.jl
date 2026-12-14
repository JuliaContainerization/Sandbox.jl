"""
    Mount

What goes at a destination in the sandbox: a [`Bind`](@ref), [`Overlay`](@ref),
[`Tmpfs`](@ref) or [`Symlink`](@ref), or, among the default mounts, `Sandbox.Devpts()` and
`Sandbox.CgroupView()`.
"""
abstract type Mount end

"""
    Bind(source; writable=false, devices=false, optional=false)

The host path `source` (a directory or a file), including the mounts below it.

- `writable`: writes go to `source`; otherwise it is read-only, including the mounts
  below it.
- `devices`: allow opening device nodes such as `/dev/kvm`. On Linux, a read-only
  mount still allows writes to a device if its permissions allow them. Bind only
  the nodes the command needs. Setuid bits never take effect.
- `optional`: skip it if `source` doesn't exist, rather than fail.
"""
struct Bind <: Mount
    source::String
    writable::Bool
    devices::Bool
    optional::Bool
end
Bind(source::AbstractString; writable::Bool=false, devices::Bool=false, optional::Bool=false) =
    Bind(String(source), writable, devices, optional)

"""
    Overlay(source; readonly=false)
    Overlay([source, ...]; readonly=false)

The host directory `source`, with changes that go to the config's `persist` directory (or
are gone after the run without one) instead of `source`.

Several sources are stacked as overlayfs lists its lower directories: topmost first.  A
file in one hides the same file in the ones after it, so that, say,
`"/etc" => Overlay([generated, joinpath(rootfs, "etc")])` puts generated files in place
of the rootfs's, while the rest of its `/etc` shows through.

The changes are kept per destination: with `readonly=true`, an overlay shows (read-only)
what an earlier overlay at the same destination wrote to the same `persist` directory,
over its sources.

Only these constructors are public: `Overlay`'s fields and its other constructors are
internal and may change.
"""
struct Overlay <: Mount
    sources::Vector{String}
    readonly::Bool
    function Overlay(sources::Vector{String}, readonly::Bool)
        isempty(sources) && throw(ArgumentError("an overlay needs at least one source"))
        return new(sources, readonly)
    end
end
Overlay(source::AbstractString; readonly::Bool=false) = Overlay([String(source)], readonly)
Overlay(sources::AbstractVector{<:AbstractString}; readonly::Bool=false) =
    Overlay(String.(sources), readonly)
Base.:(==)(a::Overlay, b::Overlay) = a.sources == b.sources && a.readonly == b.readonly
Base.hash(m::Overlay, h::UInt) = hash(m.readonly, hash(m.sources, hash(Overlay, h)))

"""
    Tmpfs(; size=nothing, mode=0o755)

A fresh tmpfs, of at most `size` bytes (an integer, or a string such as `"1G"` or `"50%"`
of the memory; by default, half of the memory), whose root directory has permissions
`mode`.
"""
struct Tmpfs <: Mount
    size::Union{Nothing,String}
    mode::UInt16
    function Tmpfs(; size::Union{Nothing,Integer,AbstractString}=nothing, mode::Integer=0o755)
        if size !== nothing
            size = string(size)
            occursin(r"^[0-9]+[kKmMgG%]?$", size) || throw(ArgumentError("invalid tmpfs size \"$(size)\""))
        end
        0 <= mode <= 0o7777 || throw(ArgumentError("invalid mode $(string(mode, base=8))"))
        return new(size, mode)
    end
end

"""
    Symlink(target)

A symbolic link to `target`, a Linux path that is kept as it is, relative or not, and
resolved in the sandbox.  A link that is already there with the same target is fine;
anything else there is an error.
"""
struct Symlink <: Mount
    target::String
end
Symlink(target::AbstractString) = Symlink(String(target))

"""
    Sandbox.Devpts()

A new instance of devpts, for the pseudo-terminals of the sandbox.
"""
struct Devpts <: Mount end

"""
    Sandbox.CgroupView()

The sandbox's cgroup, read-only, as the root of a cgroup2 hierarchy: limits can be read
but not changed, and no other cgroup is visible.  On hosts without cgroup2, an empty
read-only directory.
"""
struct CgroupView <: Mount end

# The launcher's arguments for mounting `m` at `dest`, with `hostpath` applied to its
# sources.
operation(dest, m::Bind, hostpath=identity) = String[
    string("--", m.writable ? "" : "ro-", m.devices ? "dev-" : "", "bind", m.optional ? "-try" : ""),
    hostpath(m.source), dest]
# The launcher takes the lower layers bottom first, then the top layer.
function operation(dest, m::Overlay, hostpath=identity)
    args = String[]
    for i in length(m.sources):-1:2
        push!(args, "--overlay-src", hostpath(m.sources[i]))
    end
    push!(args, m.readonly ? "--ro-overlay" : "--overlay", hostpath(first(m.sources)), dest)
    return args
end
operation(dest, m::Mount, hostpath) = operation(dest, m)
operation(dest, m::Tmpfs) = String["--tmpfs", dest,
    join(["mode=$(string(m.mode, base=8))"; m.size === nothing ? String[] : ["size=$(m.size)"]], ",")]
operation(dest, m::Symlink) = String["--symlink", m.target, dest]
operation(dest, ::Devpts) = String["--devpts", dest]
operation(dest, ::CgroupView) = String["--cgroup", dest]

"""
    Sandbox.default_mounts()

The mounts every sandbox gets before those of its config, unless it says
`defaults=false`: a fresh `/dev` with the usual device nodes, pseudo-terminals and
`/dev/shm`, the `/sys` of the Linux system that runs the launcher read-only, and a read-only view of the sandbox's cgroup.
(/proc is always the procfs of the sandbox's PID namespace.)

The sources of these binds are paths of the Linux system that runs the launcher: the
host, or a VM on a host that runs the launcher in one.  A bind of the same path in a
config's `mounts` is a host path.
"""
function default_mounts()
    mounts = Pair{String,Mount}["/dev" => Tmpfs(mode=0o755)]
    for node in ("null", "zero", "random", "urandom")
        push!(mounts, "/dev/$(node)" => Bind("/dev/$(node)"; writable=true, devices=true))
    end
    append!(mounts, Pair{String,Mount}[
        # Sandbox.jl 2 doesn't provide /dev/full to nested sandboxes.
        "/dev/full" => Bind("/dev/full"; writable=true, devices=true, optional=true),
        "/dev/tty" => Bind("/dev/tty"; writable=true, devices=true, optional=true),
        "/dev/pts" => Devpts(),
        "/dev/ptmx" => Symlink("pts/ptmx"),
        "/dev/fd" => Symlink("/proc/self/fd"),
        "/dev/stdin" => Symlink("/proc/self/fd/0"),
        "/dev/stdout" => Symlink("/proc/self/fd/1"),
        "/dev/stderr" => Symlink("/proc/self/fd/2"),
        "/dev/shm" => Tmpfs(mode=0o1777),
        "/sys" => Bind("/sys"),
        "/sys/fs/cgroup" => CgroupView(),
    ])
    return mounts
end

# Destinations, `cwd` and symlink targets are paths in the sandbox, so Linux paths
# whatever the host: these helpers don't use Base's path functions, which follow the host
# (on Windows, `normpath` turns `/` into `\`, and a backslash separates components).

# The components of a Linux path, with `.` and `..` resolved lexically.
function linux_components(path::AbstractString)
    components = String[]
    for c in split(path, '/'; keepempty=false)
        if c == ".."
            isempty(components) || pop!(components)
        elseif c != "."
            push!(components, c)
        end
    end
    return components
end

# Normalizes a destination, lexically; the launcher resolves it in the sandbox.
function destination(path::AbstractString)
    startswith(path, '/') || throw(ArgumentError("mount destination \"$(path)\" is not absolute"))
    components = linux_components(path)
    isempty(components) && throw(ArgumentError("the root of the sandbox is its `rootfs`, not a mount"))
    path = "/" * join(components, '/')
    within(path, "/proc") && throw(ArgumentError("mount destination \"$(path)\" is in /proc, which the sandbox mounts itself"))
    return path
end

# Both destinations are normalized, so a prefix must end at a component boundary.
within(path, dir) = startswith(path, dir) && (path == dir || path[ncodeunits(dir)+1] == '/')

# The mounts given to `SandboxConfig`, in order: a vector as it is, a dictionary with
# parents before their children.
function normalize_mounts(mounts::AbstractVector)
    normalized = Pair{String,Mount}[]
    for m in mounts
        m isa Pair && m.first isa AbstractString && m.second isa Mount ||
            throw(ArgumentError("mounts must be `destination => mount` pairs, not $(repr(m))"))
        push!(normalized, destination(m.first) => m.second)
    end
    return normalized
end
normalize_mounts(mounts::AbstractDict) =
    sort!(normalize_mounts(collect(mounts)); by=m -> linux_components(m.first))
