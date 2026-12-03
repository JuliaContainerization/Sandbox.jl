using Pkg, Scratch, Preferences, Sandbox

sandbox_uuid = Base.UUID("9307e30f-c43e-9ca7-d17c-c2dc59df670d")
sdir = get_scratch!(sandbox_uuid, "local_sandbox")

if Sys.isapple()
    # Build the macOS helper against SandboxVM_jll's libkrun, with the entitlement that
    # creating a VM takes, and tell SandboxVM_jll to use it.  What runs in the VM, built
    # for Linux, remains the JLL's.
    libkrun = Sandbox.SandboxVM_jll.libkrun_jll.artifact_dir
    run(`make -C $(@__DIR__) bindir=$(sdir) libkrun=$(libkrun) $(sdir)/sandbox_vm`)
    run(`/usr/bin/codesign --sign - --force --entitlements $(@__DIR__)/sandbox_vm.entitlements $(sdir)/sandbox_vm`)
    jll_uuid = Base.UUID("1a8af304-e408-5ac1-87b5-d1f6ccd95885")
    set_preferences!(jll_uuid, "sandbox_vm_path" => joinpath(sdir, "sandbox_vm"); force=true)
else
    # Use `cc` to build the launcher, and tell UserNSSandbox_jll to use it
    run(`make -C $(@__DIR__) -j$(Sys.CPU_THREADS) bindir=$(sdir)`)
    jll_uuid = Base.UUID("b88861f7-1d72-59dd-91e7-a8cc876a4984")
    set_preferences!(jll_uuid, "sandbox_path" => joinpath(sdir, "userns_sandbox"); force=true)
end
