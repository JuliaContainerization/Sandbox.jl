using Test, Sandbox, SHA, Sockets

using Sandbox: command

# What the VM of the macOS backend adds to the launcher: the helper's process stands for
# the whole sandbox, the standard streams cross into the VM, and host files are shared.
# (No `devnull` for output: CI agents on macOS may not write `/dev/null`.)

vm_config(; kwargs...) =
    SandboxConfig(; rootfs=Sandbox.debian_rootfs(), env=Dict("PATH" => default_path), kwargs...)
vm_run(cmd; stdin=devnull, kwargs...) = sandbox_run_in(vm_config(; kwargs...), cmd; stdin)
function sandbox_run_in(config, cmd; stdin=devnull)
    out, err = IOBuffer(), IOBuffer()
    p = run(pipeline(command(config, ignorestatus(cmd)); stdin, stdout=out, stderr=err))
    return p, String(take!(out)), String(take!(err))
end

# Starts `script`, waits until it prints "ready", sends `sig`, and returns the process.
function signal_when_ready(script, sig; kwargs...)
    p = open(command(vm_config(; kwargs...), `/bin/sh -c $(script)`), "r")
    while !eof(p) && readline(p) != "ready" end
    @test process_running(p)
    kill(p, sig)
    wait(p)
    return p
end

@testset "VM" begin
    @testset "status and signals" begin
        p = signal_when_ready("trap 'exit 0' TERM; echo ready; sleep 100 & wait", Base.SIGTERM)
        @test (p.exitcode, p.termsignal) == (0, 0)
        p = signal_when_ready("echo ready; sleep 100 & wait", Base.SIGTERM)
        @test p.termsignal == Base.SIGTERM
        p = signal_when_ready("echo ready; sleep 100 & wait", Base.SIGINT)
        @test p.termsignal == Base.SIGINT
        # A signal the command handles doesn't cut its output short
        p = open(command(vm_config(), `/bin/sh -c "trap 'seq 1 20000; exit 0' USR1; echo ready; sleep 100 & wait"`), "r")
        @test readline(p) == "ready"
        kill(p, 30)  # SIGUSR1 on macOS
        @test read(p, String) == join(1:20000, '\n') * '\n'
        wait(p)
        @test (p.exitcode, p.termsignal) == (0, 0)
        p = vm_run(`/bin/sh -c 'exit 143'`)[1]
        @test (p.exitcode, p.termsignal) == (143, 0)
        @test vm_run(`/bin/sh -c 'kill -KILL $$'`)[1].termsignal == Base.SIGKILL
    end

    @testset "killed while starting, after $(delay) s" for delay in (0.0, 0.05, 0.1, 0.2)
        p = run(pipeline(command(vm_config(), `/bin/sleep 100`); stdout=IOBuffer(), stderr=IOBuffer()); wait=false)
        sleep(delay)
        kill(p)
        @test timedwait(() -> !process_running(p), 10) == :ok
        @test p.termsignal == Base.SIGTERM
    end

    @testset "persist" begin
        persist = new_persist_dir()
        try
            @test success(vm_run(`/bin/sh -c 'echo one > /kept'`; persist)[1])
            # Another sandbox can't use it at the same time
            p = open(command(vm_config(; persist), `/bin/sh -c 'echo ready; sleep 100'`), "r")
            @test readline(p) == "ready"
            q, out, err = vm_run(`/bin/true`; persist)
            @test q.exitcode == 125
            @test occursin("in use by another sandbox", err)
            # Killing the helper ends the VM, and leaves an image the next run can use:
            # with what the last finished run wrote, or more
            kill(p, Base.SIGKILL)
            wait(p)
            q, out, err = vm_run(`/bin/sh -c 'cat /kept; echo two > /kept'`; persist)
            @test (success(q), out) == (true, "one\n")
            @test vm_run(`/bin/cat /kept`; persist)[2] == "two\n"
            @test readdir(persist) == ["state.img"]
        finally
            remove_persist(persist, :userns)
        end
    end

    @testset "killed while formatting, after $(delay) s" for delay in (0.0, 0.1, 0.2, 0.3)
        persist = new_persist_dir()
        try
            p = run(pipeline(command(vm_config(; persist), `/bin/sh -c 'echo x > /kept'`);
                             stdout=IOBuffer(), stderr=IOBuffer()); wait=false)
            sleep(delay)
            kill(p, Base.SIGKILL)
            wait(p)
            # Whatever the first run got to, the next one works
            q, out, err = vm_run(`/bin/sh -c 'echo y >> /kept; cat /kept'`; persist)
            @test success(q)
            @test out in ("y\n", "x\ny\n")
            @test readdir(persist) == ["state.img"]
        finally
            remove_persist(persist, :userns)
        end
    end

    @testset "a build and its extraction, as BinaryBuilder2 runs them" begin
        # Its mounts: trees from the host as overlay lower layers, a stacked /etc, the
        # build's directories kept in persist, a writable cache, a single file; then a
        # read-only overlay of an empty directory at the same destination, to copy the
        # build's products out through a writable bind
        mktempdir() do dir
            toolchain = mkpath(joinpath(dir, "toolchain", "bin"))
            write(joinpath(toolchain, "tool"), "#!/bin/sh\necho built by \$0 > \"\$1\"\n")
            chmod(joinpath(toolchain, "tool"), 0o755)
            etc = mkpath(joinpath(dir, "etc"))
            write(joinpath(etc, "generated"), "generated\n")
            cache, out, empty = mkpath.(joinpath.(dir, ["cache", "out", "empty"]))
            meta = joinpath(dir, "meta.toml")
            write(meta, "name = \"x\"\n")
            rootfs = Sandbox.debian_rootfs()
            persist = new_persist_dir()
            try
                build = vm_config(; persist, mounts=[
                    "/opt/toolchain" => Overlay(dirname(toolchain)),
                    "/etc" => Overlay([etc, joinpath(rootfs, "etc")]),
                    "/workspace/srcdir" => Overlay(empty),
                    "/workspace/destdir" => Overlay(empty),
                    "/cache" => Bind(cache; writable=true),
                    "/meta.toml" => Bind(meta),
                ])
                script = raw"""
                    set -e
                    cat /etc/generated /meta.toml > /workspace/srcdir/log
                    test -s /etc/passwd
                    mkdir -p /workspace/destdir/bin /workspace/destdir/share/doc
                    /opt/toolchain/bin/tool /workspace/destdir/bin/prog
                    chmod 755 /workspace/destdir/bin/prog
                    for i in $(seq 1 500); do echo $i > /workspace/destdir/share/doc/$i; done
                    ln -s ../bin/prog /workspace/destdir/share/link
                    echo hit > /cache/entry
                    """
                p, o, e = sandbox_run_in(build, `/bin/sh -c $(script)`)
                @test (success(p), e) == (true, "")
                @test read(joinpath(cache, "entry"), String) == "hit\n"

                extract = vm_config(; persist, mounts=[
                    "/workspace/destdir" => Overlay(empty; readonly=true),
                    "/out" => Bind(out; writable=true),
                ])
                p, o, e = sandbox_run_in(extract, `/bin/cp -a /workspace/destdir/. /out/`)
                @test (success(p), e) == (true, "")
                @test read(joinpath(out, "bin", "prog"), String) == "built by /opt/toolchain/bin/tool\n"
                # `cp -a` creates the file as 0700, then sets its mode through the
                # `system.posix_acl_access` xattr, which the framework's virtiofs keeps as
                # an xattr on the host instead of applying it to the mode
                @test_broken filemode(joinpath(out, "bin", "prog")) & 0o777 == 0o755
                @test length(readdir(joinpath(out, "share", "doc"))) == 500
                @test readlink(joinpath(out, "share", "link")) == "../bin/prog"
                @test isempty(readdir(empty))
            finally
                remove_persist(persist, :userns)
            end
        end
    end

    @testset "standard streams" begin
        # Binary data, more than any buffer, both ways, and on both outputs at once
        data = rand(UInt8, 8 * 2^20)
        @test read(pipeline(command(vm_config(), `/bin/cat`); stdin=IOBuffer(data))) == data
        out, err = IOBuffer(), IOBuffer()
        script = "head -c 4000000 /dev/urandom | tee /dev/stderr | sha256sum"
        @test success(pipeline(command(vm_config(), `/bin/sh -c $(script)`); stdout=out, stderr=err))
        err = take!(err)
        @test length(err) == 4_000_000
        @test split(String(take!(out)))[1] == bytes2hex(sha256(err))
        # The VM's console, in verbose mode, doesn't get in the way of stderr
        out, err = IOBuffer(), IOBuffer()
        @test success(pipeline(command(vm_config(; verbose=true), `/bin/sh -c "head -c 4000000 /dev/zero | tee /dev/stderr | wc -c"`);
                               stdout=out, stderr=err))
        @test strip(String(take!(out))) == "4000000"
        @test count(iszero, take!(err)) == 4_000_000
        # A reader that stops early ends the command, which gets SIGPIPE
        p = open(command(vm_config(), `/usr/bin/yes`), "r")
        @test readline(p) == "y"
        close(p)
        @test timedwait(() -> !process_running(p), 10) == :ok
        # Output that nobody reads doesn't keep a signal from ending the command
        p = open(command(vm_config(), `/usr/bin/yes`), "r")
        sleep(1)
        kill(p)
        @test timedwait(() -> !process_running(p), 10) == :ok
        @test p.termsignal == Base.SIGTERM
        close(p)
        # A command that is done waits for its output to be read, unless a signal comes.
        # (The command's pipe in the VM takes all of this output, our pipe doesn't.)
        p = open(command(vm_config(), `/bin/sh -c 'seq 1 18000; exit 3'`), "r")
        sleep(2)
        @test process_running(p)
        kill(p)
        @test timedwait(() -> !process_running(p), 10) == :ok
        @test p.exitcode == 3
        close(p)
        # A command that is done doesn't wait for stdin to end
        p = open(command(vm_config(), `/bin/echo done`), "r+")
        @test readline(p) == "done"
        @test timedwait(() -> !process_running(p), 10) == :ok
        @test success(p)
        close(p)
        # Output written just before exiting is all there
        @test read(command(vm_config(), `/bin/sh -c 'seq 1 100000; exit 3'`) |> ignorestatus, String) ==
              join(1:100000, '\n') * '\n'
    end

    @testset "arguments and environment" begin
        args = ["", " ", "a b", "'\"\$x`", "line\nbreak", "tab\there", "ünïcødé", "x"^100_000, "--", "-e"]
        env = Dict("PATH" => default_path, "EQ" => "a=b=c", "NL" => "1\n2", "EMPTY" => "")
        p, out, err = sandbox_run_in(vm_config(; env), `/bin/sh -c 'for a in "$@"; do printf "%s\0" "$a"; done; env -0' -- $(args)`)
        @test success(p)
        fields = split(out, '\0')
        @test fields[1:length(args)] == args
        @test issubset(["EQ=a=b=c", "NL=1\n2", "EMPTY="], fields[length(args)+1:end])
    end

    @testset "files on the host" begin
        mktempdir() do dir
            # Files the sandbox creates belong to the user, with the modes it gave them
            p = vm_run(`/bin/sh -c 'umask 022; echo a > /w/f; chmod 640 /w/f; mkdir -m 700 /w/d; ln -s f /w/l'`;
                       mounts=["/w" => Bind(dir; writable=true)], uid=0)[1]
            @test success(p)
            @test filemode(joinpath(dir, "f")) & 0o777 == 0o640
            @test filemode(joinpath(dir, "d")) & 0o777 == 0o700
            @test stat(joinpath(dir, "f")).uid == Sandbox.getuid()
            @test readlink(joinpath(dir, "l")) == "f"

            # A single file is bound alone, writable or not
            write(joinpath(dir, "one"), "1")
            write(joinpath(dir, "sibling"), "s")
            p, out, err = vm_run(`/bin/sh -c 'cat /one; echo 2 > /one; ls / | grep -c sibling'`;
                                 mounts=["/one" => Bind(joinpath(dir, "one"); writable=true)])
            @test out == "10\n"
            @test read(joinpath(dir, "one"), String) == "2\n"
            p, out, err = vm_run(`/bin/sh -c 'echo 3 > /one'`; mounts=["/one" => Bind(joinpath(dir, "one"))])
            @test !success(p)
            @test read(joinpath(dir, "one"), String) == "2\n"

            # The case of names is as the host's filesystem keeps it in a bind, and as
            # Linux does in what an overlay adds
            mkdir(joinpath(dir, "case"))
            mkdir(joinpath(dir, "empty"))
            insensitive = (touch(joinpath(dir, "case", "A")); isfile(joinpath(dir, "case", "a")))
            rm(joinpath(dir, "case", "A"))
            p, out, err = vm_run(`/bin/sh -c 'echo 1 > /b/A; echo 2 > /b/a; cat /b/A; echo 1 > /o/A; echo 2 > /o/a; cat /o/A'`;
                                 mounts=["/b" => Bind(joinpath(dir, "case"); writable=true), "/o" => Overlay(joinpath(dir, "empty"))])
            @test success(p)
            @test out == (insensitive ? "2\n1\n" : "1\n1\n")

            # Host files the VM can't reach are an error, not an empty file
            sock = joinpath(dir, "sock")
            server = Sockets.listen(sock)
            try
                p, out, err = vm_run(`/bin/true`; mounts=["/sock" => Bind(sock)])
                @test p.exitcode == 125
                @test occursin("only directories and regular files can be shared", err)
            finally
                close(server)
            end
        end
    end

end
