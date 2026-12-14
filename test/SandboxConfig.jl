using Test, Sandbox, Base.BinaryPlatforms
using Sandbox: Devpts, CgroupView, default_mounts, command, operation

# The mounts, defaults included, in the order the launcher mounts them.
all_mounts(config) = [Sandbox.active_defaults(config); config.mounts]

# The launcher operations of `config` (without persist, tmpfs_size or hostname).
operations(config) = (args = first(Sandbox.launcher_invocation(config, `/bin/true`));
                      args[findfirst(==("--gid"), args)+2:findfirst(==("--"), args)-1])

@testset "SandboxConfig" begin
    rootfs = "/rootfs"

    @testset "minimal config" begin
        config = SandboxConfig(; rootfs)
        @test config.rootfs == rootfs
        @test isempty(config.mounts)
        @test config.defaults
        @test isempty(config.env)
        @test config.cwd == "/"
        @test (config.uid, config.gid) == (0, 0)
        @test config.persist === nothing
        @test config.mode == :userns
        @test all_mounts(config) == default_mounts()
    end

    @testset "mounts" begin
        # A vector keeps its order, also for repeated destinations
        mounts = ["/b" => Bind("/x"), "/a/c" => Tmpfs(), "/a" => Bind("/y"), "/b" => Symlink("t")]
        config = SandboxConfig(; rootfs, mounts, defaults=false)
        @test config.mounts == mounts
        @test operations(config) == ["--ro-bind", "/x", "/b", "--tmpfs", "/a/c", "mode=755",
                                     "--ro-bind", "/y", "/a", "--symlink", "t", "/b"]

        # A dictionary goes parents first, component-wise
        config = SandboxConfig(; rootfs, defaults=false, mounts=Dict(
            "/usr/lib/x" => Tmpfs(), "/usr-local" => Tmpfs(), "/usr" => Tmpfs(), "/usr/lib" => Tmpfs()))
        @test first.(config.mounts) == ["/usr", "/usr/lib", "/usr/lib/x", "/usr-local"]

        # Destinations are normalized
        config = SandboxConfig(; rootfs, defaults=false, mounts=["/a//b/../c/" => Tmpfs()])
        @test first.(config.mounts) == ["/a/c"]
        config = SandboxConfig(; rootfs, defaults=false, mounts=["//a/./b/../../../c" => Tmpfs()])
        @test first.(config.mounts) == ["/c"]

        # Destinations, `cwd` and symlink targets are Linux paths on every host: a
        # backslash is an ordinary character, and a target is kept as it is
        config = SandboxConfig(; rootfs, defaults=false, cwd="/w\\x",
                               mounts=["/a\\b/" => Tmpfs(), "/l" => Symlink("../x/./y")])
        @test first.(config.mounts) == ["/a\\b", "/l"]
        @test config.cwd == "/w\\x"
        @test operations(config)[end-2:end] == ["--symlink", "../x/./y", "/l"]
        @test Sandbox.within("/a/b", "/a") && Sandbox.within("/a", "/a")
        @test !Sandbox.within("/ab", "/a") && !Sandbox.within("/a\\b", "/a")

        # Any collection of pairs will do
        for mounts in (Any["/a" => Tmpfs()], Pair{String,Any}["/a" => Tmpfs()], Dict{String,Any}("/a" => Tmpfs()))
            @test SandboxConfig(; rootfs, mounts).mounts == ["/a" => Tmpfs()]
        end

        @testset "operations" begin
            for (mount, op) in [
                    Bind("/s") => ["--ro-bind", "/s", "/d"],
                    Bind("/s"; writable=true) => ["--bind", "/s", "/d"],
                    Bind("/s"; devices=true) => ["--ro-dev-bind", "/s", "/d"],
                    Bind("/s"; writable=true, devices=true, optional=true) => ["--dev-bind-try", "/s", "/d"],
                    Bind("/s"; optional=true) => ["--ro-bind-try", "/s", "/d"],
                    Overlay("/s") => ["--overlay", "/s", "/d"],
                    Overlay("/s"; readonly=true) => ["--ro-overlay", "/s", "/d"],
                    # Lower layers go to the launcher bottommost first
                    Overlay(["/top", "/mid", "/base"]) =>
                        ["--overlay-src", "/base", "--overlay-src", "/mid", "--overlay", "/top", "/d"],
                    Overlay(["/top", "/base"]; readonly=true) =>
                        ["--overlay-src", "/base", "--ro-overlay", "/top", "/d"],
                    Tmpfs() => ["--tmpfs", "/d", "mode=755"],
                    Tmpfs(size="1G", mode=0o1777) => ["--tmpfs", "/d", "mode=1777,size=1G"],
                    Tmpfs(size=1024) => ["--tmpfs", "/d", "mode=755,size=1024"],
                    Symlink("../t") => ["--symlink", "../t", "/d"],
                    Devpts() => ["--devpts", "/d"],
                    CgroupView() => ["--cgroup", "/d"],
                ]
                @test operations(SandboxConfig(; rootfs, defaults=false, mounts=["/d" => mount])) == op
            end
        end
    end

    @testset "defaults" begin
        defaults = first.(default_mounts())
        @test defaults[1] == "/dev"
        @test "/dev/null" in defaults && "/dev/shm" in defaults && "/sys/fs/cgroup" in defaults
        # They come first, and a mount at or above one replaces it
        config = SandboxConfig(; rootfs, mounts=["/dev/shm" => Tmpfs(size="8G"), "/data" => Bind("/data")])
        @test operations(config) == reduce(vcat, operation(dest, m) for (dest, m) in all_mounts(config))
        dests = first.(all_mounts(config))
        @test dests == [filter(!=("/dev/shm"), defaults); "/dev/shm"; "/data"]
        @test all_mounts(config)[end-1] == ("/dev/shm" => Tmpfs(size="8G"))
        config = SandboxConfig(; rootfs, mounts=["/dev" => Bind("/dev"; writable=true, devices=true)])
        @test first.(all_mounts(config)) == ["/sys", "/sys/fs/cgroup", "/dev"]
        @test operations(config) == reduce(vcat, operation(dest, m) for (dest, m) in all_mounts(config))
        config = SandboxConfig(; rootfs, mounts=["/de" => Tmpfs(), "/sys/./fs/" => Tmpfs()])
        @test "/dev/null" in first.(Sandbox.active_defaults(config))
        @test "/sys/fs/cgroup" ∉ first.(Sandbox.active_defaults(config))
        # Without defaults, only what is asked for
        config = SandboxConfig(; rootfs, defaults=false, mounts=["/dev/shm" => Tmpfs()])
        @test first.(all_mounts(config)) == ["/dev/shm"]
    end

    Sys.islinux() && @testset "command" begin
        config = SandboxConfig(; rootfs, env=Dict("A" => "1", "B" => "2"), cwd="/work", uid=1, gid=2,
                               hostname="sandy", persist="/persist", tmpfs_size="2G", verbose=true)
        cmd = command(config, setenv(`/bin/echo hi`, "B" => "3", "C" => "4"))
        args = cmd.exec
        @test args[1] == Sandbox.UserNSSandbox_jll.sandbox_path
        @test "--verbose" in args
        @test "--privileged" ∉ args
        for (opt, value) in ("--rootfs" => rootfs, "--cd" => "/work", "--uid" => "1", "--gid" => "2",
                             "--hostname" => "sandy", "--persist" => "/persist", "--tmpfs-size" => "2G")
            @test args[findfirst(==(opt), args) + 1] == value
        end
        @test args[end-2:end] == ["--", "/bin/echo", "hi"]
        # The command's environment adds to the config's
        @test cmd.env == ["A=1", "B=3", "C=4"]

        # Execution flags carry over
        cmd = command(config, Cmd(`/bin/true`; ignorestatus=true, detach=true, cpus=UInt16[0]))
        @test cmd.ignorestatus
        @test cmd.flags & Base.UV_PROCESS_DETACHED != 0
        @test cmd.cpus == UInt16[0]
        @test !command(config, `/bin/true`).ignorestatus

        # The working directory is the config's
        @test_throws ArgumentError command(config, Cmd(`/bin/true`; dir="/tmp"))

        # In sudo mode, the environment goes through `env`, with our ids
        config = SandboxConfig(; rootfs, env=Dict("A" => "1"), mode=:sudo)
        cmd = command(config, `/bin/true`)
        @test cmd.exec[1:5] == ["sudo", "/usr/bin/env", "-i", "--", "A=1"]
        @test cmd.exec[6:7] == ["SUDO_UID=$(Sandbox.getuid())", "SUDO_GID=$(Sandbox.getgid())"]
        @test "--privileged" in cmd.exec
        @test isempty(cmd.env)
    end

    Sys.isapple() && @testset "command (VM)" begin
        config = SandboxConfig(; rootfs, env=Dict("A" => "1", "B" => "2"), cwd="/work", uid=1, gid=2,
                               persist="/persist", verbose=true, mounts=[
            "/r" => Bind("/src/r"), "/w" => Bind("/src/w"; writable=true), "/also" => Bind("/src/r"),
            "/o" => Overlay(["/src/top", "/rootfs"]), "/t" => Tmpfs()])
        cmd = command(config, setenv(`/bin/echo hi`, "B" => "3", "C" => "4"))
        args = cmd.exec
        @test args[1] == Sandbox.SandboxVM_jll.sandbox_vm_path
        sep = findfirst(==("--"), args)
        helper, launcher = args[2:sep-1], args[sep+1:end]
        @test helper[1:4] == ["--guest", Sandbox.SandboxVM_jll.guest, "--verbose", "--persist"]
        @test helper[5] == "/persist"
        # Each host path is shared once, writable only for a writable bind, and the
        # launcher gets the paths of the shares in the VM
        @test helper[6:end] == ["--share", "s1=/rootfs", "--share", "s2=/src/r", "--rw-share", "s3=/src/w",
                                "--share", "s4=/src/top",
                                "--env", "A=1", "--env", "B=3", "--env", "C=4"]
        @test launcher[findfirst(==("--rootfs"), launcher)+1] == "/mnt/s1"
        @test launcher[findfirst(==("--persist"), launcher)+1] == Sandbox.VM_PERSIST_DIR
        @test "--verbose" in launcher
        @test launcher[end-2:end] == ["--", "/bin/echo", "hi"]
        @test ["--ro-bind", "/mnt/s2", "/r"] ⊆ launcher && ["--bind", "/mnt/s3", "/w"] ⊆ launcher
        @test ["--overlay-src", "/mnt/s1", "--overlay", "/mnt/s4", "/o"] ⊆ launcher
        # The command's environment goes to the launcher; the helper's own is where its
        # libraries and temporary files are
        @test all(var -> startswith(var, "DYLD_FALLBACK_LIBRARY_PATH=") || startswith(var, "TMPDIR="), cmd.env)

        # Execution flags carry over
        cmd = command(config, Cmd(`/bin/true`; ignorestatus=true, detach=true, cpus=UInt16[0]))
        @test cmd.ignorestatus
        @test cmd.flags & Base.UV_PROCESS_DETACHED != 0
        @test cmd.cpus == UInt16[0]
        @test_throws ArgumentError command(config, Cmd(`/bin/true`; dir="/tmp"))

        # No sudo, and no emulation yet
        @test_throws ArgumentError command(SandboxConfig(; rootfs, mode=:sudo), `/bin/true`)
        @test_throws ArgumentError command(SandboxConfig(; rootfs, multiarch=[Platform("x86_64", "linux")]), `/bin/true`)
        @test_throws ArgumentError run(SandboxConfig(; rootfs, multiarch=[Platform("x86_64", "linux")]), `/bin/true`)
        @test command(SandboxConfig(; rootfs, multiarch=[Platform("aarch64", "linux")]), `/bin/true`) isa Cmd
    end

    @testset "launcher invocation" begin
        # What a host that runs the launcher elsewhere (a VM, WSL2) builds on: host paths
        # are mapped, and nothing else is, even where it looks the same
        config = SandboxConfig(; rootfs="/h/root", cwd="/h/root", env=Dict("A" => "/h/root"),
                               persist="/h/persist", mounts=[
            "/h/b" => Bind("/h/b"; writable=true),
            "/null" => Bind("/dev/null"; writable=true, devices=true),
            "/o" => Overlay(["/h/top", "/h/base"]; readonly=true),
            "/l" => Symlink("/h/root"),
            "/sys" => Bind("/sys"),
        ])
        hostpath(path) = startswith(path, "/h/") ? "/vm/" * path[4:end] : "/vm" * path
        args, env = Sandbox.launcher_invocation(config, setenv(`/h/root/x /h/b`, "B" => "/h/b");
                                                 hostpath, persist="/run/sandbox/persist")
        @test args[findfirst(==("--rootfs"), args)+1] == "/vm/root"
        @test args[findfirst(==("--cd"), args)+1] == "/h/root"
        @test args[findfirst(==("--persist"), args)+1] == "/run/sandbox/persist"
        mounts = args[findfirst(==("--gid"), args)+2:findfirst(==("--"), args)-1]
        # The default mounts' sources belong to the system that runs the launcher, while a
        # bind of the same path in the config is a host path; the defaults below `/sys`
        # are replaced
        i = findfirst(==("--dev-bind"), mounts)
        @test mounts[i+1:i+2] == ["/dev/null", "/dev/null"]
        @test "--cgroup" ∉ mounts && count(==("/sys"), mounts) == 1
        @test mounts[end-16:end] == ["--bind", "/vm/b", "/h/b",
                                     "--dev-bind", "/vm/dev/null", "/null",
                                     "--overlay-src", "/vm/base", "--ro-overlay", "/vm/top", "/o",
                                     "--symlink", "/h/root", "/l",
                                     "--ro-bind", "/vm/sys", "/sys"]
        @test args[findfirst(==("--"), args)+1:end] == ["/h/root/x", "/h/b"]
        @test env == ["A=/h/root", "B=/h/b"]
    end

    @testset "errors" begin
        @test_throws ArgumentError SandboxConfig(; rootfs="rootfs")
        @test_throws ArgumentError SandboxConfig(; rootfs, cwd="work")
        @test_throws ArgumentError SandboxConfig(; rootfs, persist="")
        config = SandboxConfig(; rootfs)
        if hasfield(Cmd, :uid)
            @test_throws ArgumentError command(config, Cmd(`/bin/true`; uid=UInt32(123)))
            @test_throws ArgumentError command(config, Cmd(`/bin/true`; gid=UInt32(123)))
        end
        @test_throws ArgumentError command(config, Cmd(`/bin/true`; env=["missing_value"]))
        for name in ("", "A=B")
            @test_throws ArgumentError command(SandboxConfig(; rootfs, env=Dict(name => "x")), `/bin/true`)
        end
        @test_throws ArgumentError SandboxConfig(; rootfs, cwd="C:\\work")
        @test_throws ArgumentError SandboxConfig(; rootfs, mounts=["C:\\d" => Tmpfs()])
        @test_throws ArgumentError SandboxConfig(; rootfs, mode=:docker)
        @test_throws ArgumentError SandboxConfig(; rootfs, mounts=["d" => Tmpfs()])
        @test_throws ArgumentError SandboxConfig(; rootfs, mounts=["/" => Tmpfs()])
        @test_throws ArgumentError SandboxConfig(; rootfs, mounts=["/a/.." => Tmpfs()])
        @test_throws ArgumentError SandboxConfig(; rootfs, mounts=["/proc/sys" => Tmpfs()])
        @test_throws ArgumentError SandboxConfig(; rootfs, mounts=["/d" => Bind("relative")])
        @test_throws ArgumentError SandboxConfig(; rootfs, mounts=["/d" => Overlay("relative")])
        @test_throws ArgumentError SandboxConfig(; rootfs, mounts=["/d" => Overlay(["/a", "relative"])])
        @test_throws ArgumentError Overlay(String[])
        @test Overlay("/a") == Overlay(["/a"])
        @test hash(Overlay(["/a", "/b"])) == hash(Overlay(["/a", "/b"]))
        @test Overlay(["/a", "/b"]) != Overlay(["/b", "/a"])
        @test Overlay("/a") != Overlay("/a"; readonly=true)
        @test_throws ArgumentError SandboxConfig(; rootfs, mounts=["/d" => "/s"])
        @test_throws ArgumentError SandboxConfig(; rootfs, mounts=["/d" => Overlay("/a"), "/d/" => Overlay("/b")])
        @test_throws ArgumentError SandboxConfig(; rootfs, tmpfs_size="lots")
        @test_throws ArgumentError Tmpfs(size="1T")
        @test_throws ArgumentError Tmpfs(mode=0o10000)
        @test_throws ArgumentError SandboxConfig(; rootfs, multiarch=[Platform("armv6l", "linux")])
        @test_throws ArgumentError SandboxConfig(; rootfs, multiarch=[Platform(arch(HostPlatform()), "windows")])
    end
end
