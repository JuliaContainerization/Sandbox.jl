// The protocol between the macOS helper (`sandbox_vm`) and the guest's init
// (`sandbox_init`), over vsock connections that the guest opens to the host.
//
// The guest opens four connections to VM_PORT, in this order, and sends one byte on each
// to say which it is: VM_STREAM_CONTROL, then VM_STREAM_STDIN, VM_STREAM_STDOUT and
// VM_STREAM_STDERR.  Integers are little-endian, and strings are a u32 length followed by
// that many bytes, without a terminator.  The guest's init refuses a request of another
// VM_PROTOCOL_VERSION than its own, with an error on the command's stderr and status 125.
//
// On the control connection, each message is a u8 type, a u32 length, and that many bytes:
//
//   host -> guest
//     VM_MSG_REQUEST   u32 VM_PROTOCOL_VERSION, u32 uid, u32 gid, u8 persist (VM_PERSIST_*),
//                      u8 tty (1 to run the launcher on a terminal), u16 rows, u16 columns
//                      (the terminal's size, 0 without one),
//                      u32 n and n shares (string tag, u8 kind VM_SHARE_*, string name),
//                      u32 n and n strings (the launcher's arguments),
//                      u32 n and n strings (the environment, `NAME=value`)
//     VM_MSG_SIGNAL    the name of a signal for the launcher, such as "TERM"
//     VM_MSG_PUBLISHED the new persist image is in place: the guest may start the command
//     VM_MSG_CREDIT    u8 stream (VM_STREAM_STDOUT or VM_STREAM_STDERR), u32 n: the host
//                      has passed on n more bytes of that stream
//     VM_MSG_CLOSED    u8 stream: the host's reader of that stream is gone, so the guest
//                      closes the command's end, and ends the stream
//     VM_MSG_WINSIZE   u16 rows, u16 columns: the host's terminal has a new size
//
//   guest -> host
//     VM_MSG_FORMATTED the new persist image is formatted and mounted: the host may put it
//                      in place, and answers with VM_MSG_PUBLISHED
//     VM_MSG_STATUS    how the launcher ended: "E <code>", optionally followed by a space
//                      and an error message, or "K <signal name>" for a signal of
//                      VM_SIGNALS (another is "E <128 + its Linux number>", as a shell
//                      reports it), sent once the persist image is unmounted, and before
//                      the output streams end
//
// With a terminal, the launcher's standard streams are all a pseudo-terminal of the
// guest's, of which the stdin stream carries the input and the stdout stream the output;
// the stderr stream ends at once.  Without one, they are pipes.
//
// The other connections carry the launcher's standard streams as chunks: a u32 length
// and that many bytes, where a length of 0 ends the stream.  Closing a connection is not
// how a stream ends, because libkrun turns the host closing a socket into a reset.
//
// libkrun passes what the guest sends to the host with a blocking write, which stops the
// whole VM, signals included, while the host's socket is full, and libkrun's sockets
// take 8 KiB (`net.local.stream.sendspace` on macOS).  So the guest sends no more of an
// output stream, chunk lengths included, than VM_WINDOW bytes beyond what the host has
// acknowledged with VM_MSG_CREDIT, which leaves room for the init's own messages.
#ifndef VM_PROTOCOL_H
#define VM_PROTOCOL_H

#define VM_PROTOCOL_VERSION 2
#define VM_PORT 1024

#define VM_STREAM_CONTROL 'c'
#define VM_STREAM_STDIN 'i'
#define VM_STREAM_STDOUT 'o'
#define VM_STREAM_STDERR 'e'

#define VM_MSG_REQUEST 'R'
#define VM_MSG_SIGNAL 'S'
#define VM_MSG_PUBLISHED 'P'
#define VM_MSG_FORMATTED 'F'
#define VM_MSG_STATUS 'X'
#define VM_MSG_CREDIT 'C'
#define VM_MSG_CLOSED 'D'
#define VM_MSG_WINSIZE 'W'

#define VM_WINDOW 6144

#define VM_PERSIST_NONE 0
#define VM_PERSIST_EXISTING 1
#define VM_PERSIST_NEW 2

// A directory, or a single file shared through its parent directory, read-only or not.
#define VM_SHARE_DIR 0
#define VM_SHARE_DIR_RW 1
#define VM_SHARE_FILE 2
#define VM_SHARE_FILE_RW 3

// Where the guest mounts the persist image, and the directory in it that the launcher
// gets as its persist directory.
#define VM_PERSIST_MOUNT "/mnt/persist"
#define VM_PERSIST_DIR "/mnt/persist/state"

// Signals by name, since their numbers differ between macOS and Linux.
#define VM_SIGNALS(X) \
  X(HUP) X(INT) X(QUIT) X(ILL) X(TRAP) X(ABRT) X(BUS) X(FPE) X(KILL) X(USR1) X(SEGV) \
  X(USR2) X(PIPE) X(ALRM) X(TERM) X(XCPU) X(XFSZ) X(VTALRM) X(PROF) X(SYS)

#endif
