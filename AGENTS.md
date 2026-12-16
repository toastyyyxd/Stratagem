# AGENTS.md

Half-built engine. `src/main.zig` is a stub, so a passing `zig build` says very
little. The io layer has its own tests and smoke checks.

We work on the `dev` branch.

## Toolchain

- We use Zig **0.18.0-dev** nightly from `zig2nix`'s `zig-master` via the flake.
  We enter the flake with `direnv allow` or `nix develop` for toolchain work,
  and we keep `zls` from the flake on the same compiler generation as `zig`.
- Zig 0.18 uses `bitpack struct`, rejects `@bitCast` between `extern struct`s,
  exposes reflection through `field_names`/`field_types`/`field_values`/
  `decl_names`, uses `.debug/.safe/.fast/.small` optimize modes, and aliases
  `std.builtin` to `std.lang`.
- `nix flake update` moves the nightly and churns source. We read the compiler
  error and migrate to the new nightly.

## Commands

```sh
nix develop -c zig build                  # install step, builds src/main.zig only
nix develop -c zig build run              # runs the stub
nix develop -c zig build test             # compiles+runs src/tests.zig
nix develop -c zig build test-epoll       # tests with the Linux backend forced to epoll
nix develop -c zig build check-io         # Linux io smoke check
nix develop -c zig build check-io-epoll   # forced epoll io smoke check
nix develop -c zig build check-io-fallback
nix build .#default                       # packaged binary
nix run .#default
```

`zig build` accepts `-Doptimize=Debug|ReleaseSafe|ReleaseFast|ReleaseSmall`.
Other `check-io-*` steps cross-build the same smoke check for FreeBSD, macOS
and Windows.

## Layout

- `src/` holds the live tree (`mem/`, `orca/`, `gpu/`, `io/`, `utils/`).
- `docs/` holds io design and decision notes.
- `src/io/` holds this tree's own io layer, one backend per platform (io_uring,
  epoll, kqueue, IOCP). We keep it independent of zio, and the Linux syscall
  shim retains the MIT attribution in `src/io/NOTICE.md`.
- `.zig-cache/` and `zig-pkg/` are generated build and package caches and stay
  gitignored. We treat them as read-only.
- `scratch/` and `src-old/` are ignored archives for probes and old source
  snapshots. They stay outside the build and commits.

## Dependencies

- `z-wgpu-native` is an external repo, fetched by Zig as a package from the
  `v1.4.0-zig0.18-dev` tag in `build.zig.zon` and also used as a flake input
  for its build inputs. We fix bugs in `z-wgpu-native`.
- `conduit` is the external queue library, pinned in `build.zig.zon`. We import
  `conduit` rather than maintaining another queue in this tree. Its benchmarks
  and tests live in the conduit repo.
- CI and Nix packaging can use checkouts of `z-wgpu-native` and `conduit`.
- Windows APIs use thin declarations where needed (`src/io/sys/windows.zig`,
  `src/mem/VirtualPageAllocator.zig`, `src/gpu/surface.zig`). We keep new Win32
  use in a thin layer.
- `hwloc` provides its own `.pc` file. `diffz`, `z-wgpu-native`, and `conduit`
  come from `build.zig.zon`, and Zig fetches them into its package cache.

## Verify

- For a mechanical change, we run `nix develop -c zig build` and `zig build test`.
- For an io change, we also run `zig build test-epoll` and the applicable
  `check-io*` steps. Other backends need their cross-build or VM host.
- When a change touches a module outside main's imports, we add a temporary
  import or a test so the compiler analyses it.
- For a flake change, we run `nix build .#default` (ReleaseSafe, full dependency
  graph) and the devshell build. We run `nix run .#default` for the binary.

## Comments

- Write comments as quick notes while coding. Don't stop to design the
  comment. Write the thought, trim what the code already says, and move on.
- Put the action first and the reason after it, usually with `because`. Don't
  put the action after `so`, because the reader has to hold the reason and then
  work out what we do.
- You don't have to cover every branch. Explain the part that isn't obvious.
- Use short clauses and plain words. Avoid chaining clauses.
- Use "we" when it helps. Don't start every line with it. A short comment can
  omit the subject, and a condition or because-clause can lead. `can`, `can't`,
  `should` and `probably` are fine when a hard verb sounds stiff.
- The fixed tags are `NB`, `Usage`, `TODO`, `XXX` and `HACK`. They label
  comments and stand outside the prose rules.
- We run `./.github/scripts/check-comments.sh` after comment edits.

The example shows the shape, not a formula. It gives the rule, then the failure
that follows, plus a short aside with no subject.

```zig
// we have to publish the new owner before arming, because if we don't, a cancel
// that arrives during arming won't see an owner and cannot forward to this worker
// pinning is best effort
```

## Commits

- We write Conventional Commits 1.0.0 messages. We use a `<type>(<scope>)`
  header with a short lowercase summary, keep one logical change per commit,
  and mark breaking changes with `!` in the header.
- We keep the message to a header. We put context in the diff.
- We run `zig fmt` on files we touch.

We keep this file short and general and add rules that apply broadly.
