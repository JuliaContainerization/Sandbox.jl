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
helper_dirs() = filter(startswith("sandbox_vm."), readdir(tempdir()))

# Starts `script`, waits until it prints "ready", sends `sig`, and returns the process and
# what it printed after, which it reads after `delay` seconds.  A run that takes over
# `timeout` seconds is killed.
function signal_when_ready(script, sig; timeout=30, delay=0, kwargs...)
    p = open(command(vm_config(; kwargs...), `/bin/sh -c $(script)`), "r")
    timer = Timer(_ -> kill(p, Base.SIGKILL), timeout)
    try
        while !eof(p) && readline(p) != "ready" end
        @test process_running(p)
        kill(p, sig)
        sleep(delay)
        output = read(p, String)
        wait(p)
        return p, output
    finally
        close(timer)
        process_running(p) && kill(p, Base.SIGKILL)
        wait(p)
    end
end

@testset "VM" begin
    leftovers = helper_dirs()

    @testset "status and signals" begin
        p, _ = signal_when_ready("trap 'exit 0' TERM; echo ready; sleep 100 & wait", Base.SIGTERM)
        @test (p.exitcode, p.termsignal) == (0, 0)
        p, _ = signal_when_ready("echo ready; sleep 100 & wait", Base.SIGTERM)
        @test p.termsignal == Base.SIGTERM
        p, _ = signal_when_ready("echo ready; sleep 100 & wait", Base.SIGINT)
        @test p.termsignal == Base.SIGINT
        # What a command that a signal ends writes last is there, even if it takes a moment
        # to be read: more than our pipe holds, but not more than the VM's
        p, out = signal_when_ready("trap 'seq 1 20000; trap - TERM; kill -TERM \$\$' TERM; echo ready; sleep 100 & wait",
                                   Base.SIGTERM; delay=0.3)
        @test (p.termsignal, out) == (Base.SIGTERM, join(1:20000, '\n') * '\n')
        # A signal the command handles doesn't cut its output short
        p, out = signal_when_ready("trap 'seq 1 20000; exit 0' USR1; echo ready; sleep 100 & wait", 30)  # SIGUSR1 on macOS
        @test out == join(1:20000, '\n') * '\n'
        @test (p.exitcode, p.termsignal) == (0, 0)
        p = vm_run(`/bin/sh -c 'exit 143'`)[1]
        @test (p.exitcode, p.termsignal) == (143, 0)
        @test vm_run(`/bin/sh -c 'kill -KILL $$'`)[1].termsignal == Base.SIGKILL
        # A signal that macOS doesn't have (SIGPWR, 30 on Linux) ends the run as a shell says
        p = vm_run(`/bin/sh -c 'kill -PWR $$'`)[1]
        @test (p.exitcode, p.termsignal) == (128 + 30, 0)
    end

    @testset "killed while starting, after $(delay) s" for delay in (0.0, 0.05, 0.1, 0.2)
        p = run(pipeline(command(vm_config(), `/bin/sleep 100`); stdout=IOBuffer(), stderr=IOBuffer()); wait=false)
        sleep(delay)
        kill(p)
        @test timedwait(() -> !process_running(p), 10) == :ok
        @test p.termsignal == Base.SIGTERM
    end

    # Without a SIGKILL, the helper's socket directory is gone at the end
    @test helper_dirs() ⊆ leftovers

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

        # As on Linux, a missing directory is created
        parent = new_persist_dir()
        try
            persist = joinpath(parent, "a", "b")
            @test success(vm_run(`/bin/true`; persist)[1])
            @test readdir(persist) == ["state.img"]
            # An image that isn't a file is an error, and so is a directory whose image
            # paths would be too long
            rm(joinpath(persist, "state.img"))
            mkdir(joinpath(persist, "state.img"))
            q, out, err = vm_run(`/bin/true`; persist)
            @test q.exitcode == 125
            @test occursin("isn't a file", err)
            # (a path of 1012 bytes, so that `state.img` fits in PATH_MAX and
            # `state.img.new` doesn't, from a parent of any length)
            left, parts = 1012 - sizeof(parent), String[]
            while left > 202
                push!(parts, "x"^200)
                left -= 201
            end
            persist = mkpath(joinpath(parent, parts..., "x"^(left - 1)))
            q, out, err = vm_run(`/bin/true`; persist)
            @test q.exitcode == 125
            @test occursin("too long a path", err)
        finally
            remove_persist(parent, :userns)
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
                @test filemode(joinpath(out, "bin", "prog")) & 0o777 == 0o755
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
        # The same with the VM's console on stderr too
        out, err = IOBuffer(), IOBuffer()
        script = "head -c 4000000 /dev/zero | tee /dev/stderr | wc -c"
        @test success(pipeline(command(vm_config(; verbose=true), `/bin/sh -c $(script)`);
                               stdout=out, stderr=err))
        @test strip(String(take!(out))) == "4000000"
        @test count(iszero, take!(err)) == 4_000_000
        # A reader that stops early ends the command, which gets SIGPIPE
        p = open(command(vm_config(), `/usr/bin/yes`), "r")
        @test readline(p) == "y"
        close(p)
        @test timedwait(() -> !process_running(p), 10) == :ok
        @test p.termsignal == Base.SIGPIPE
        # Output that can't be written for another reason fails the run
        mktemp() do path, io
            err = IOBuffer()
            p = open(path, "r") do readonly
                run(pipeline(ignorestatus(command(vm_config(), `/bin/echo hi`)); stdout=readonly, stderr=err))
            end
            @test p.exitcode == 125
            @test occursin("sandbox: writing stdout: Bad file descriptor", String(take!(err)))
        end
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

    # On a terminal, the command gets one of its own in the VM.  `pty_driver.py` plays the
    # terminal, which Julia can't make.
    quietly(cmd) = success(pipeline(cmd; stdout=IOBuffer(), stderr=IOBuffer()))
    python = Sys.which("python3")
    if python === nothing || !(try quietly(`$(python) -c ''`) catch; false end)
        @warn "Skipping the terminal tests, which need python3"
    else @testset "terminal" begin
        # Plays `script` against `cmd` in a sandbox on a new terminal
        function on_terminal(script, cmd; env=Dict{String,String}(), kwargs...)
            env = merge(Dict("PATH" => default_path, "PS1" => "PROMPT> ", "TERM" => "dumb"), env)
            c = command(vm_config(; env, kwargs...), cmd)
            return play(script, c.exec, c.env)
        end
        function play(script, argv, env)
            mktemp() do path, io
                foreach(v -> occursin('\n', v) || println(io, "env ", v), env)
                print(io, script)
                close(io)
                out = read(`$(python) -I $(joinpath(@__DIR__, "pty_driver.py")) $(path) $(argv)`, String)
                header, output = split(out, "\n---\n"; limit=2)
                m = match(r"^status=(\S+) restored=(\S) error=(.*)$", header)
                return (; status=m[1], restored=m[2] == "1", error=m[3], output)
            end
        end

        # All three streams are the terminal, of the host's size and following it, and
        # the command's status is the run's
        r = on_terminal("""
            size 30 90
            expect ready
            resize 50 100
            expect resized
            """, `/bin/bash -c 'for f in 0 1 2; do test -t $f && echo tty$f; done; stty size
                                echo via-tty > /dev/tty; echo err >&2; echo ready
                                while [ "$(stty size)" != "50 100" ]; do sleep 0.1; done
                                echo resized; exit 3'`)
        @test (r.status, r.restored, r.error) == ("3", true, "-")
        @test occursin("tty0\r\ntty1\r\ntty2\r\n30 90\r\nvia-tty\r\nerr\r\nready\r\nresized\r\n", r.output)

        # A background job that never reads stdin must not stop on SIGTTIN or SIGTTOU.
        r = on_terminal("background\n", `/bin/true`)
        @test (r.status, r.restored) == ("0", true)

        # Job control: Ctrl-C and Ctrl-Z reach the foreground job, not the shell.  (The
        # quotes keep the echo of what is typed from matching what the command prints.)
        r = on_terminal(raw"""
            expect PROMPT>
            send set -o | grep monitor\r
            expect monitor\s+on
            expect PROMPT>
            send sh -c 'echo run""ning; exec sleep 100'\r
            expect running
            send \x03
            expect PROMPT>
            send echo status=$?\r
            expect status=130
            expect PROMPT>
            send sh -c 'echo run""ning; exec sleep 100'\r
            expect running
            send \x1a
            expect Stopped
            expect PROMPT>
            send kill -9 %1\r
            expect PROMPT>
            send echo ba""ck\r
            expect back
            expect PROMPT>
            send exit 7\r
            """, `/bin/bash --norc -i`)
        @test (r.status, r.restored, r.error) == ("7", true, "-")

        # Output, more than the VM's window, is intact but for the terminal's line endings
        r = on_terminal("", `/usr/bin/seq 1 100000`)
        @test (r.status, r.restored) == ("0", true)
        @test r.output == join(1:100000, "\r\n") * "\r\n"

        # With stderr on another terminal, the standard streams are pipes.  (macOS keeps
        # DYLD_* variables from reaching python, so the helper's come as an argument.)
        c = command(vm_config(), `/bin/sh -c 'test -t 0 && echo tty || echo piped'`)
        dyld = only(filter(startswith("DYLD_FALLBACK_LIBRARY_PATH="), c.env))
        other_stderr = """
            import os, sys
            m, s = os.openpty()
            os.set_inheritable(m, True)
            os.dup2(s, 2)
            os.execve(sys.argv[2], sys.argv[2:], dict(os.environ, DYLD_FALLBACK_LIBRARY_PATH=sys.argv[1]))
            """
        r = play("expect piped\n", [python, "-I", "-c", other_stderr, split(dyld, '=', limit=2)[2], c.exec...], c.env)
        @test (r.status, r.error) == ("0", "-")

        # A read already in progress when the shell backgrounds the job must
        # not stop it when the user types at the prompt.
        c_bg = command(vm_config(), `/bin/sh -c 'echo ready; sleep 1'`)
        r = play("expect ready\nbg\nsend hello\\r\n",
                 [python, "-I", "-c", other_stderr, split(dyld, '=', limit=2)[2], c_bg.exec...], c_bg.env)
        @test (r.status, r.error) == ("0", "-")

        # but not with stderr on /dev/tty, which is the same terminal
        dev_tty = replace(other_stderr, "m, s = os.openpty()" => "s = os.open('/dev/tty', os.O_RDWR)",
                          "os.set_inheritable(m, True)\n" => "")
        r = play("expect tty\n", [python, "-I", "-c", dev_tty, split(dyld, '=', limit=2)[2], c.exec...], c.env)
        @test (r.status, r.error) == ("0", "-")

        # A signal for the helper ends the command, and the terminal is as it was
        r = on_terminal("expect ready\nsignal $(Int(Base.SIGTERM))\n", `/bin/sh -c 'echo ready; sleep 100'`)
        @test (r.status, r.restored) == ("-$(Int(Base.SIGTERM))", true)

        # As `run` from a Julia on a terminal does it.  With stdout or stderr elsewhere,
        # the standard streams are pipes, as without a terminal.
        code = """
            using Sandbox
            config = SandboxConfig(; rootfs=Sandbox.debian_rootfs(),
                                   env=Dict("PATH" => "$(default_path)", "PS1" => "PROMPT> ", "TERM" => "dumb"))
            check = Sandbox.command(config, `/bin/sh -c 'test -t 0 && echo tty || echo piped'`)
            print(read(check, String))
            run(pipeline(check; stderr=IOBuffer()))
            p = run(ignorestatus(Sandbox.command(config, `/bin/bash --norc -i`)))
            println("julia: ", p.exitcode)
            # libkrun's console, on the terminal, leaves it and our stderr as they were
            verbose = SandboxConfig(; rootfs=Sandbox.debian_rootfs(), verbose=true)
            run(pipeline(Sandbox.command(verbose, `/bin/true`); stdout=IOBuffer()))
            F_GETFL, O_NONBLOCK = 3, 0x4  # macOS's
            println("non-blocking: ", ccall(:fcntl, Cint, (Cint, Cint), 2, F_GETFL) & O_NONBLOCK != 0)
            """
        julia = `$(Base.julia_cmd()) --project=$(Base.active_project()) --startup-file=no`
        @test quietly(`$(julia) -e 'using Sandbox'`)  # precompiled, before the timeouts start
        julia = `$(julia) -e $(code)`
        r = play(raw"""
            expect piped
            expect piped
            expect PROMPT>
            send sh -c 'echo run""ning; exec sleep 100'\r
            expect running
            send \x03
            expect PROMPT>
            send exit 5\r
            expect julia: 5
            expect non-blocking: false
            """, julia.exec, ["$(k)=$(v)" for (k, v) in ENV])
        @test (r.status, r.restored, r.error) == ("0", true, "-")
    end end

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
