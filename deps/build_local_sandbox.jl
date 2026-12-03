using Pkg, Scratch, Preferences, Sandbox

sandbox_uuid = Base.UUID("9307e30f-c43e-9ca7-d17c-c2dc59df670d")
sdir = get_scratch!(sandbox_uuid, "local_sandbox")

if Sys.isapple()
    # The macOS helper, signed with the entitlement that creating a VM takes, and what it
    # boots: Alpine's kernel for VMs and an initramfs with the modules that the sandbox
    # needs, busybox to load them, and the guest's binaries from UserNSSandbox_jll.  They
    # go where `Sandbox.vz_dir()` looks.
    vzdir = mkpath(joinpath(sdir, "vz"))
    run(`make -C $(@__DIR__) bindir=$(vzdir) $(vzdir)/sandbox_vz`)

    downloads = mkpath(joinpath(sdir, "downloads"))
    function fetch(url, sha256)
        path = joinpath(downloads, basename(url))
        if !isfile(path) || split(readchomp(`shasum -a 256 $(path)`))[1] != sha256
            run(`curl -fsSL -o $(path) $(url)`)
            actual = split(readchomp(`shasum -a 256 $(path)`))[1]
            actual == sha256 || error("$(url) has checksum $(actual), not $(sha256)")
        end
        dir = joinpath(downloads, basename(url) * ".d")
        if !isdir(dir)
            # Alpine's packages are gzipped tarballs one after another; bsdtar reads them all
            staging = mktempdir(downloads)
            run(`tar -xf $(path) -C $(staging)`)
            # another build may have got there first
            isdir(dir) ? rm(staging; recursive=true) : mv(staging, dir)
        end
        return dir
    end
    alpine = "https://dl-cdn.alpinelinux.org/alpine/v3.22/main/aarch64"
    kernel = fetch("$(alpine)/linux-virt-6.12.120-r0.apk",
                   "132433447d0470f36d56d4141abaddcae99abe8d21f198d06d416dcb6c795a4d")
    busybox = fetch("$(alpine)/busybox-static-1.37.0-r21.apk",
                    "0abd6363fa000084690b08e3df5500c3ea890a641d6807666c06ad2b0fa60541")
    guest = fetch("https://github.com/JuliaBinaryWrappers/UserNSSandbox_jll.jl/releases/download/UserNSSandbox-v2026.12.0/UserNSSandbox.v2026.12.0.aarch64-linux-musl.tar.gz",
                  "04f70a17df59b8dcca52ce430ff64982032baca4a141d01d8dbcbc2b0e1499f8")

    # The kernel is an EFI zboot image, whose payload is the gzipped `Image` that the
    # framework boots.
    zboot = read(joinpath(kernel, "boot", "vmlinuz-virt"))
    String(zboot[5:8]) == "zimg" && String(zboot[25:28]) == "gzip" || error("unexpected kernel image")
    offset, size = reinterpret(UInt32, zboot[9:16])
    # Written beside where they go, and renamed there at the end, as helpers or other
    # builds may be running
    staging = mktempdir(vzdir)
    staged(name) = joinpath(staging, name)
    open(staged("Image"), "w") do io
        run(pipeline(`gunzip -c`; stdin=IOBuffer(zboot[offset+1:offset+size]), stdout=io))
    end

    # The modules, in the order they load, and those for `--network`
    modules = ["rng-core", "virtio-rng", "vsock", "vmw_vsock_virtio_transport_common", "vmw_vsock_virtio_transport",
               "fuse", "virtiofs", "virtio_blk", "crc16", "mbcache", "jbd2", "crc32c_generic",
               "ext4", "overlay"]
    net_modules = ["failover", "net_failover", "virtio_net", "af_packet"]
    moddir = only(readdir(joinpath(kernel, "lib", "modules"); join=true))
    modpaths = Dict(replace(f, ".ko.gz" => "") => joinpath(root, f)
                    for (root, _, files) in walkdir(moddir) for f in files if endswith(f, ".ko.gz"))

    init = raw"""
        #!/bin/busybox sh
        # Loads the modules, brings up the network for `--network`, and starts `sandbox_init`
        # on a root that the launcher can `pivot_root` away from, which the initramfs isn't.
        # The framework restarts a VM that resets, so a failure powers it off instead.
        b=/bin/busybox
        fail() { echo "sandbox: $1" >&2; $b poweroff -f; }
        for m in $($b cat /lib/modules/load); do $b insmod /lib/modules/$m.ko || fail "can't load $m"; done
        $b mount -t proc proc /proc || fail "can't mount /proc"
        if $b grep -qw sandbox.network /proc/cmdline; then
            for m in $($b cat /lib/modules/network); do $b insmod /lib/modules/$m.ko || fail "can't load $m"; done
            $b ip link set eth0 up || fail "no eth0"
            # It stays in the background, to renew the lease of a long-running VM
            $b udhcpc -n -i eth0 -s /bin/dhcp >/dev/null || fail "no network"
        fi
        $b umount /proc || fail "can't unmount /proc"
        $b mount --bind /vm /vm && cd /vm && $b mount --move . / || fail "can't move the root"
        exec $b chroot . /sandbox_init
        """
    dhcp = raw"""
        #!/bin/busybox sh
        b=/bin/busybox
        if [ "$1" = deconfig ]; then
            $b ip addr flush dev $interface
        elif [ "$1" = bound ] || [ "$1" = renew ]; then
            $b ip addr replace $ip/${mask:-24} dev $interface
            for r in $router; do $b ip route replace default via $r dev $interface; break; done
        fi
        """

    # A newc cpio archive, of files that belong to root
    entries = Tuple{String,UInt32,Vector{UInt8}}[]
    dir!(path) = push!(entries, (path, 0o040755, UInt8[]))
    file!(path, data; mode=0o100755) = push!(entries, (path, mode, data))
    foreach(dir!, ["dev", "proc", "sys", "bin", "lib", "lib/modules", "vm"])
    foreach(d -> dir!("vm/$d"), ["dev", "proc", "sys", "mnt", "tmp"])
    file!("init", Vector{UInt8}(init))
    file!("bin/dhcp", Vector{UInt8}(dhcp))
    file!("bin/busybox", read(joinpath(busybox, "bin", "busybox.static")))
    file!("lib/modules/load", Vector{UInt8}(join(modules, '\n')); mode=0o100644)
    file!("lib/modules/network", Vector{UInt8}(join(net_modules, '\n')); mode=0o100644)
    for m in [modules; net_modules]
        file!("lib/modules/$m.ko", read(`gunzip -c $(modpaths[m])`); mode=0o100644)
    end
    for f in ["sandbox_init", "sandbox", "mke2fs"]
        file!("vm/$f", read(joinpath(guest, "bin", f)))
    end
    open(staged("initramfs"), "w") do io
        pad(n) = write(io, zeros(UInt8, (4 - n % 4) % 4))
        for (ino, (name, mode, data)) in enumerate([entries; [("TRAILER!!!", UInt32(0), UInt8[])]])
            fields = [ino, mode, 0, 0, 1, 0, length(data), 0, 0, 0, 0, ncodeunits(name) + 1, 0]
            write(io, "070701", join(string.(fields; base=16, pad=8)), name, '\0')
            pad(110 + ncodeunits(name) + 1)
            write(io, data)
            pad(length(data))
        end
    end
    for name in ["Image", "initramfs"]
        Base.Filesystem.rename(staged(name), joinpath(vzdir, name))
    end
    rm(staging)
else
    # Use `cc` to build the launcher, and tell UserNSSandbox_jll to use it
    run(`make -C $(@__DIR__) -j$(Sys.CPU_THREADS) bindir=$(sdir)`)
    jll_uuid = Base.UUID("b88861f7-1d72-59dd-91e7-a8cc876a4984")
    set_preferences!(jll_uuid, "sandbox_path" => joinpath(sdir, "userns_sandbox"); force=true)
end
