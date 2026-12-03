bindir := .
CFLAGS := -std=c99 -O2 -g
LDFLAGS := -static -static-libgcc

# The launcher, and the init of the VM in which the macOS helper runs it
all: $(bindir)/userns_sandbox $(bindir)/sandbox_init

%.o: %.c
	$(CC) -c $(CFLAGS) -o $@ $<

$(bindir)/userns_sandbox: userns_sandbox.o userns_common.o
	$(CC) $(LDFLAGS) -o $@ $^

# openpty is in libutil before glibc 2.34, and musl's libutil is empty
sandbox_init.o: sandbox_init.c vm_protocol.h
$(bindir)/sandbox_init: sandbox_init.o
	$(CC) $(LDFLAGS) -o $@ $^ -lutil

# The macOS helper, against libkrun in $(libkrun); to create a VM, it needs the hypervisor
# entitlement in sandbox_vm.entitlements.
libkrun := /usr/local
$(bindir)/sandbox_vm: sandbox_vm.c vm_protocol.h
	$(CC) -std=c11 -O2 -g -o $@ $< -I$(libkrun)/include -L$(libkrun)/lib -lkrun

clean:
	rm -f *.o $(bindir)/userns_sandbox $(bindir)/sandbox_init $(bindir)/sandbox_vm
