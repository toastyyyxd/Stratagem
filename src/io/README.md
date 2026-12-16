Each thread has its own backend "instance" like a ring or an iocp port.
IO could be seen as a job outside the job system, it works the same as a job A calling job X (io work) that will call job B (completion).
im going to mix between "worker" and "thread" a lot, and also "job" and "workload" a lot. its basically the same thing.

`Request` is caller owned, i.e. in a job state or allocated somehow presumably, must stay valid until its actually completed or cancelled and confirmed by the kernel.
The completion job works inline so probably don't put any large work directly as the completion job. We should probably implement a switch that decides whether to run inline or submitUnlocalized, but for now we can have job B call a job C.

Since our pool implementation is schizophrenic we need to figure out how to let a worker with pending io retire/sleep. This is also why we don't support under win 8.1. Sleep uses io now instead of a futex, and then we use io (something like send_msg) to wake a thread. 
BACK TO THE COMPLETION JOB, this means the completion job probably shouldn't run inline IF it the thread is sleeping, thats why THEN we don't run it inline.
On epoll/kqueue/iocp and io_uring cancels, we can't send into a handle on any thread, it has to be the owner thread, so the driver does forwarding for epoll/kqueue/iocp in a treiber stack. io_uring that is not a cancel has the kernel serialize it for us, which is probably better for performance.
On all backends, completions end up on the owner thread. *effectively* all backends provide the same behaviour now but forwarding does mean maybe worse performance.

When using io, **always drain and/or cancel before closing**, io nor the pool handles this for you since it's a massive pain in the ass to deal with even more state. Caller deals with it in application code or whatever abstraction we're using.

## Backends
linux goes to io_uring, whatever capabilities are probed.
if theres literally no io_uring like on android with seccomp then we use epoll.
bsd and macos use kqueue, but macos is different sometimes and its untested.
windows uses iocp and we need windows 8.1 or above.

iocp and io_uring have native file io
epoll and kqueue use sidecar threads
anywhere we say "standing", it means something like multishot. it IS multishot whereever its supported.

"standing" stuff needs buffers. so we have a pool of slabs per sized tier. e.g. 4kib\*1024, 16kib\*256, 64kib\*64.
io_uring also keeps a ringbuffer of them per tier per worker.
others just go straight to the global pool.

## Workarounds
- io_uring can do stuff on different rings but can only cancel on the owner ring.
  therefore we put a CAS on the state bits word thing
- standing recv/accept stays on that thread forever, so either the completions pile up or we never actually sleep while forwarding constantly
  therefore to ACTUALLY sleep/retire a thread, we have to move the handle
  on io_uring we cancel, reap until there's no `MORE`, then arm on new target thread. 
  (probably should not arm before it is all reaped otherwise we get two readers)
  on iocp we move it with FileReplaceCompletionInformation.
  on others theres no real standing stuff.
  sends are pretty much one-shot so we don't have to deal with this.
  TLDR; anything standing gets migrated.
- epoll and kqueue don't actually have the "standing" operations
  so we fake them by having one readiness event do up to 32 reads or accepts before we go back to the wait.
  a read with no free slab ends the subscription with `error.NoBuffers`, same as an empty pbuf group on io_uring.
- on io_uring, the kernel does not promise to take buffers in slice order in the buffer group
  e.g. buffer group contains `[a0,a1,b0]` and our (bad) driver bundles it all up.
  we would expect the kernel to accordingly send `a0,a1` to socket A and `b0` to socket B.
  but actually the kernel could, for instance, send `a0` to socket A, *`a1` to socket B, `b0` to socket A*.
  **and worse, on top of the sends going to the wrong sockets,** the driver gets the completions back, applying the reported bytes from *`a1` actually on socket B to socket A* and *`b0` on socket A*. which would likely cause UB.
- cancel race
  1. Let two workers `A` and `B`, worker `A` is the owner of a TCP connection.
  2. Worker `A` starts a send `S1` with two buffers `X` and `Y`, and arms it.
  3. Worker `B` starts a cancel on `S1`, sets `cancel_requested`, forwards `&S1.fallback.req` to worker `A`.
  4. Worker `A` is busy or for whatever reason does process the forwarded item immediately.
  5. `X` is now complete and worker `A` runs the completion, it reads `cancel_requested` and `S1` is done (as finished or cancelled).
  7. The *workload* gets the terminal event, and frees S1's memory back into the allocator.
  8. The workload starts a new send `S2`. **The allocator gives it the memory from `S1` again.**
  9. Worker `A` gets to its inbox, it still has `&S1...`, it follows that, and actually gets to `&S2`, and cancels `S2` even though nobody cancelled it.
  therefore we use tokens.
- Multishot accept and the pbuf ring need 5.19+.
- Multishot recv needs 6.0+.
- Send bundles need 6.10+.
- Older kernels use one-shot paths.
- Capability flags are what WE implement regardless of whether or not the kernel actually has that.
  i.e. epoll, kqueue and IOCP the subscription and buffer flags are true because we emulate those operations in userspace.

## TODO
[X] epoll
[X] io_uring
[X] kqueue (freebsd vm tests)
[X] iocp (win server 2025 vm tests)
[X] standing operations (buffers, migrations)
[X] io_uring tests/fixes on different kernel versions
[X] make CI
[ ] pass CI
[X] cross builds
[ ] benchmarks
[ ] android tests and CI


## utils
```sh
nix develop -c zig build test
nix develop -c zig build test-epoll
nix develop -c zig build check-io
nix develop -c zig build check-io-epoll
nix develop -c zig build check-io-fallback
```

## Misc
See `src/io/NOTICE.md`.
