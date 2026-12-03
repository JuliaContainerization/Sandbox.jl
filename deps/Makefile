bindir := .
CFLAGS := -std=c99 -O2 -g
LDFLAGS := -static -static-libgcc

# The launcher, and the init of the VM in which the macOS helper runs it
all: $(bindir)/userns_sandbox $(bindir)/sandbox_init

%.o: %.c
	$(CC) -c $(CFLAGS) -o $@ $<

$(bindir)/userns_sandbox: userns_sandbox.o userns_common.o
	$(CC) $(LDFLAGS) -o $@ $^

sandbox_init.o: sandbox_init.c vm_protocol.h
$(bindir)/sandbox_init: sandbox_init.o
	$(CC) $(LDFLAGS) -o $@ $^

# The macOS helper, with Virtualization.framework; to create a VM, it needs the entitlement
# in sandbox_vz.entitlements, which an ad-hoc signature can give it.
$(bindir)/sandbox_vz: sandbox_vz.m vm_protocol.h sandbox_vz.entitlements
	$(CC) -fobjc-arc -O2 -g -Wall -o $@ $< -framework Foundation -framework Virtualization
	codesign --sign - --force --entitlements sandbox_vz.entitlements $@

clean:
	rm -f *.o $(bindir)/userns_sandbox $(bindir)/sandbox_init $(bindir)/sandbox_vz
