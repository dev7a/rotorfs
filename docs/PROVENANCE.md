# Third-party sources and licenses

## SSHMount: design reference for the FSKit layer

RotorFS credits MIT-licensed
[SSHMount](https://github.com/timongentzsch/SSHmount) as the design reference
for its FSKit lifecycle, item tracker and metadata cache. RotorFS contains no
SSHMount source and depends on no SSHMount library or source module.

`RotorFSUnaryFileSystem.swift` handles RotorFS broker resources and the
volume lifecycle. `RotorFSRemoteVolume.swift` implements the macOS 27 FSKit
handlers on top of the volume's Rust core. The core models
object identity, names, immutable enumeration snapshots and buffered writes,
and it addresses open objects by RotorFS server handle.
`RotorFSFileState.swift` holds the FSKit items and the files that own their
Rust records.

SSHMount's MIT notice ships in full in `ThirdParty/SSHMount-LICENSE.txt` and
in the app and extension bundles.

## libc: Darwin system types and calls

`libc` is one of the third-party crates the Rust core ships. It declares
the Darwin system calls, records and constants, which the core uses instead of
copying them.

| | |
| --- | --- |
| Crate | [`libc`](https://crates.io/crates/libc) 0.2.190, published 2026-10-02, pinned exactly in `CoreRust/Cargo.toml` with `default-features = false` |
| Source | [rust-lang/libc](https://github.com/rust-lang/libc), from crates.io; `CoreRust/Cargo.lock` records its SHA-256, `ce5d3ddc6d3fa000eb1536d85e147bfe31aacaba692ed6a876f95cb7c855be78` |
| Fetched | Cargo downloads the crate's archive from crates.io and checks it against the SHA-256 that `Cargo.lock` records before it unpacks it. It keeps the archive and its files in its own cache (`~/.cargo/registry`), and later builds use that copy. Every build, test and lint passes `--locked`, so cargo uses the version the lockfile names and fails rather than change the lockfile. `script/test.sh` fails unless `Cargo.lock` is, byte for byte, the lockfile it holds, which names the core and the crates this document lists, from crates.io with these checksums, and nothing else. It also fails if the tree holds a cargo configuration, which could replace crates.io with another source. |
| License | MIT OR Apache-2.0; RotorFS uses it under MIT. The text is in `ThirdParty/libc-LICENSE.txt` and in the app and extension bundles. |
| Build script | Reviewed statically. On macOS, `build.rs` runs only `$RUSTC --version` (through `RUSTC_WRAPPER` when one is set) and prints `cargo:` configuration lines. It compiles no C, reads no network and writes no files. |

## rustix: safe system calls for the socket layer

`rustix` provides safe functions over the Darwin system calls. The socket layer
(`control.rs`, `broker.rs`, `relay.rs` and `watch.rs`) makes its poll, recv,
send, shutdown, dup, socket, connect, fcntl (F_SETFD, F_GETFL and F_SETFL),
setsockopt, stat, lstat and geteuid calls through them instead of in `unsafe`
blocks of its own, and `control.rs` closes its socket through them too. On
Darwin each function is a short wrapper that calls the same `libc` function
and turns a failure into its errno. So it makes no system call of its own,
and a test binary that defines one of those calls still sees every one. It
brings `bitflags` and `errno`.

Two calls differ from their plain `libc` forms. Connect passes the length of
the address up to the path's terminator, which `SocketAddrUnix` also sets as
`sun_len`, rather than the whole `sockaddr_un`; Darwin reads the same
path either way. Poll's timeout goes through rustix's `Timespec`, which hands
poll(2) the same milliseconds. Calls rustix has no Darwin form of, such as
clock_gettime(CLOCK_MONOTONIC_RAW), realpath, getpeereid and
getsockopt(LOCAL_PEERPID), stay `libc` calls.

| | |
| --- | --- |
| Crate | [`rustix`](https://crates.io/crates/rustix) 1.1.6, published 2026-10-27, pinned exactly in `CoreRust/Cargo.toml` with `default-features = false` and the features `std`, `event`, `fs`, `net` and `process` |
| Source | [bytecodealliance/rustix](https://github.com/bytecodealliance/rustix), from crates.io; `CoreRust/Cargo.lock` records its SHA-256, `e5e76742e5294153d4dde1207dbec5bdd81eef6fabdc0d2118babadabfd858aa` |
| Fetched | As for `libc`. |
| License | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT; RotorFS uses it under MIT. Its MIT text names no copyright holder, so `ThirdParty/rustix-LICENSE.txt` gives the sentence of its `COPYRIGHT` file that does, then the text. The file is in the app and extension bundles. |
| Build script | Reviewed statically. On macOS, `build.rs` reads cargo's environment and checks whether one of its own source files exists. To learn which language features the compiler has, it runs `$RUSTC` (through `RUSTC_WRAPPER` when one is set) twice with `--emit=metadata` on a one-line program from its standard input, writing a probe file in `OUT_DIR` that it removes when it is done, and prints `cargo:` configuration lines. The probes only choose `cfg` flags for compiler features, which point 3 of the policy below allows: they probe nothing of the system but the compiler, and the build compiles no C and reads no network. |
| Run time | On the read path. `control.rs` moves the TCP read path's request headers, response headers and payloads (`client.rs`) and the metadata channel's transactions, and `relay.rs` moves the broker relay's bytes through the same receive and transmit. Each wrapper adds a call and a return around its system call, except poll's, which is inlined; against direct `libc` calls on an AF_UNIX socketpair, for small round trips, large reads and writes and zero-timeout polls, the wrappers make no measurable difference. Both ends of the AF_UNIX sockets between the extension and the Agent ask for 256 KiB of send and of receive space (`control.rs`'s `SOCKET_BUFFER_BYTES`, set through rustix's `sockopt`). At the macOS default of 8 KiB (`net.local.stream.sendspace` and `recvspace`), transmit on a non-blocking socket makes a send and a poll for each 8 KiB the peer drains, which runs slower than write(2) on a blocking socket; at 256 KiB the two run alike. Only the writer's send buffer moves the rate. A larger buffer would add throughput that no TCP link between two computers carries, and would only hold more bytes queued in the kernel when the TLS side drains slower than the socket fills. |

## bitflags: flag sets for rustix

`bitflags` provides the flag types that rustix's functions take and return,
such as poll's events and send's and recv's flags.

| | |
| --- | --- |
| Crate | [`bitflags`](https://crates.io/crates/bitflags) 2.13.2, published 2026-09-10, a dependency of `rustix` that `CoreRust/Cargo.lock` pins |
| Source | [bitflags/bitflags](https://github.com/bitflags/bitflags), from crates.io; `CoreRust/Cargo.lock` records its SHA-256, `3ded4057c258ba199e2d26386d3af3780957ecaee6c4ef4041c6b4b8b97c0b06` |
| Fetched | As for `libc`. |
| License | MIT OR Apache-2.0; RotorFS uses it under MIT. The text is in `ThirdParty/bitflags-LICENSE.txt` and in the app and extension bundles. |
| Build script | None (`build = false`). Its macros are `macro_rules!` macros, not procedural ones, and it has no dependencies of its own. |

## errno: the calling thread's errno

`errno` is how rustix reads the errno a failed call left, and how the core
reads and sets errno itself: a failed call's error, a cleared errno before a
call that reports failure only through it, such as readdir, errno saved and
restored around teardown, and the errno that the test binaries' made-up calls
fail with. On Darwin it reads and writes errno through libSystem's `__error()`.
It declares `__error()` itself and takes only its other calls, such as
`strerror_r`, from `libc`.

| | |
| --- | --- |
| Crate | [`errno`](https://crates.io/crates/errno) 0.3.14, published 2025-09-09, pinned exactly in `CoreRust/Cargo.toml` with `default-features = false` and the feature `std`, which `rustix` already turns on, so naming it adds nothing to the build |
| Source | [lambda-fairy/rust-errno](https://github.com/lambda-fairy/rust-errno), from crates.io; `CoreRust/Cargo.lock` records its SHA-256, `39cab71617ae0d63f51a36d69f866391735b51691dbda63cf6f96d042b63efeb` |
| Fetched | As for `libc`. |
| License | MIT OR Apache-2.0; RotorFS uses it under MIT. The text is in `ThirdParty/errno-LICENSE.txt` and in the app and extension bundles. |
| Build script | None (`build = false`). On Darwin its one dependency is `libc`. |
| Run time | Its `errno` and `set_errno` are each a call around `__error()`. The read path reaches them only when a call fails; the share server's directory listing clears errno before each readdir. |

## Crates rustix needs only on other systems

`rustix` and `errno` need these crates, directly or through `windows-sys`, on
Linux and Windows only. `Cargo.lock` names them, with their checksums, because
it records every platform's dependencies, and `script/test.sh` holds them as
part of the lockfile. No macOS build compiles or downloads them: cargo fetches
only what a build for the target needs, and the release workflow fetches for
`aarch64-apple-darwin` alone. Nothing of them ships, so the bundles carry no
notice for them.

| Crate | Published | License | SHA-256 in `Cargo.lock` |
| --- | --- | --- | --- |
| [`linux-raw-sys`](https://crates.io/crates/linux-raw-sys) 0.12.1 | 2025-12-23 | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT | `32a66949e030da00e8c7d4434b251670a91556f4144941d37452769c25d58a53` |
| [`windows-sys`](https://crates.io/crates/windows-sys) 0.61.2 | 2025-10-06 | MIT OR Apache-2.0 | `ae137229bcbd6cdf0f7b80a31df61766145077ddf49416a728b02cb3921ff3fc` |
| [`windows-link`](https://crates.io/crates/windows-link) 0.2.1 | 2025-10-06 | MIT OR Apache-2.0 | `f0805222e57f7521d6a62e36fa9163bc891acd422f971defe97d64e70d0a4fe5` |

## proptest: property tests, never shipped

proptest draws a property test's inputs from strategies and shrinks a failing
input to a smallest case. The property tests check the share protocol's
records and frames, the change journal and its Changes reply, the read
cache's transitions, the server's hello and the broker's credential against
models of their rules. proptest is a dev-dependency: cargo builds it, and
the crates it pulls in, for the core's tests and for the read benchmark
example, which links none of them, and never for the static library. Nothing
of it ships, so its licenses need no file in `ThirdParty/` or in the bundles,
and as a test-only crate it meets points 2 and 4 of the policy in
[Adding a crate](#adding-a-crate) below.

| | |
| --- | --- |
| Crate | [`proptest`](https://crates.io/crates/proptest) 1.11.0, pinned exactly under `[dev-dependencies]` in `CoreRust/Cargo.toml` with `default-features = false` and only `std`, so it neither forks a process nor times out a case, and pulls in no `rusty-fork`, `tempfile`, `wait-timeout` or `bit-set` |
| Source | [proptest-rs/proptest](https://github.com/proptest-rs/proptest), from crates.io; `CoreRust/Cargo.lock` records its SHA-256, `4b45fcc2344c680f5025fe57779faef368840d0bd1f42f216291f0dc4ace4744` |
| Established | On crates.io since 2017 and maintained in the proptest-rs organization, with a release every few months and more than 200 million downloads |
| Age | proptest is pinned at 1.11.0, and every crate it pulls in at the version the table below lists. Every pin meets point 4 of the policy in [Adding a crate](#adding-a-crate) below: each release had been published for at least seven days when it was pinned |
| Fetched | As for `libc`: from crates.io, checked against the SHA-256 that `Cargo.lock` records, with `--locked` |
| Determinism | Every property runs through `CoreRust/src/property.rs`, which drives proptest's runner itself, with a fixed case count, seed, random number generator and limits and no failure persistence. The `proptest!` macro would lay any `PROPTEST_*` variables over that configuration, so no test uses it. A run draws the same cases whatever those variables say and writes no `proptest-regressions` files |
| Build scripts | Reviewed statically. `getrandom` reads `CARGO_CFG_SANITIZE` and runs `rustc -vV` only for a Windows target; `num-traits` has `autocfg` compile one probe expression with `$RUSTC` into its `OUT_DIR`; `zerocopy` runs `$RUSTC --version`, reads its own `Cargo.toml` and prints `cargo:` configuration lines. None downloads, compiles C or writes outside its `OUT_DIR`. `proc-macro2`, `quote` and `wit-bindgen` also have build scripts, and none of them runs for macOS: the first two belong to `zerocopy-derive`, which no macOS build compiles, and `wit-bindgen`'s acts only for a wasm target |

The crates it pulls in, as `Cargo.lock` pins them:

| Crate | Version | Published | License | Built for macOS |
| --- | --- | --- | --- | --- |
| `proptest` | 1.11.0 | 2026-03-24 | MIT OR Apache-2.0 | yes |
| `bitflags` | 2.13.2 | 2026-09-10 | MIT OR Apache-2.0 | yes |
| `num-traits` | 0.2.19 | 2024-05-03 | MIT OR Apache-2.0 | yes |
| `autocfg` | 1.5.1 | 2026-05-22 | Apache-2.0 OR MIT | yes, for `num-traits`' build script |
| `rand` | 0.9.5 | 2026-07-11 | MIT OR Apache-2.0 | yes |
| `rand_core` | 0.9.5 | 2026-01-13 | MIT OR Apache-2.0 | yes |
| `rand_chacha` | 0.9.0 | 2025-01-27 | MIT OR Apache-2.0 | yes |
| `rand_xorshift` | 0.4.0 | 2025-01-27 | MIT OR Apache-2.0 | yes |
| `ppv-lite86` | 0.2.21 | 2025-03-09 | MIT OR Apache-2.0 | yes |
| `zerocopy` | 0.8.60 | 2026-10-05 | BSD-2-Clause OR Apache-2.0 OR MIT | yes |
| `getrandom` | 0.3.4 | 2025-10-14 | MIT OR Apache-2.0 | yes |
| `cfg-if` | 1.0.5 | 2026-09-16 | MIT OR Apache-2.0 | yes |
| `regex-syntax` | 0.8.11 | 2026-06-09 | MIT OR Apache-2.0 | yes |
| `unarray` | 0.1.4 | 2022-11-30 | MIT OR Apache-2.0 | yes |
| `zerocopy-derive` | 0.8.60 | 2026-10-05 | BSD-2-Clause OR Apache-2.0 OR MIT | no: `zerocopy` names it only under `cfg(any())` |
| `proc-macro2` | 1.0.107 | 2026-07-19 | MIT OR Apache-2.0 | no: `zerocopy-derive`'s |
| `quote` | 1.0.47 | 2026-07-19 | MIT OR Apache-2.0 | no: `zerocopy-derive`'s |
| `syn` | 2.0.119 | 2026-07-15 | MIT OR Apache-2.0 | no: `zerocopy-derive`'s |
| `unicode-ident` | 1.0.26 | 2026-09-17 | (MIT OR Apache-2.0) AND Unicode-3.0 | no: `proc-macro2`'s and `syn`'s |
| `r-efi` | 5.3.0 | 2025-06-17 | MIT OR Apache-2.0 OR LGPL-2.1-or-later | no: `getrandom`'s on UEFI |
| `wasip2` | 1.0.4+wasi-0.2.12 | 2026-06-12 | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT | no: `getrandom`'s on WASI |
| `wit-bindgen` | 0.57.1 | 2026-04-17 | Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT | no: `wasip2`'s |

The release workflow's notarize job runs
`cargo fetch --locked --target aarch64-apple-darwin` before it decodes any
secret. Cargo fetches a package's test-only crates too, so of the crates in
this table it downloads those marked as built for macOS and none of the
others; the release build compiles only the core, `libc`, `rustix`,
`bitflags` and `errno`.

## Adding a crate

A third-party crate is welcome when it makes the code simpler, the behavior
more robust or the build better. Add one only when all of these hold:

1. **It earns its place.** It removes real complexity or `unsafe` code,
   fixes a class of bugs, or replaces hand-rolled infrastructure. That the
   project could write it itself is no reason to refuse it, and convenience
   alone is no reason to add it.
2. **It is established.** It is widely used and actively maintained, with a
   stable release history and a reputable maintainer or organization.
3. **It is light at build time.** It has no build script that downloads,
   compiles C or probes the system unless that is clearly justified, and no
   spread of procedural macros. What it pulls in transitively counts as part
   of its cost.
4. **It is pinned and verified.** It is the newest stable version that has
   been published for at least seven days. `Cargo.lock` records it with its
   checksum, every build passes `--locked`, and its source is read before it
   is adopted, never run to inspect it.
5. **It costs nothing at run time.** Its overhead on the read path is zero or
   measured. A crate on the data path gets an A/B measurement before it
   merges.
6. **It fits the architecture.** A crate that forces an architectural change,
   such as an async runtime in the core or Objective-C bindings that move
   framework code out of Swift, needs a design discussion of its own first.

A crate used only by tests or benchmarks needs only points 2 and 4, since
nothing of it ships.

Adding or moving a crate is a reviewed pull request of its own. It updates
`Cargo.toml`, `Cargo.lock`, the lockfile check in `script/test.sh` and this
document, with a section like the one for `libc` above.

## The Rust standard library

The Rust core is a static library, so it contains the parts of the Rust
standard library it uses: core, alloc and std, with the crates std is built
from. The standard library is MIT OR Apache-2.0, with the exceptions its
toolchain lists. `ThirdParty/Rust-LICENSE.txt` collects, from the notices the
pinned toolchain ships in `share/doc/rust/`, those for the code the core's
static library contains: the in-tree exceptions, compiler-builtins' compiler-rt
code and the third-party crates std is built from. The app and extension
bundles carry it.

## Geist, Geist Mono and Instrument Serif: the website's fonts

The website sets its text in Geist, its code in Geist Mono and its main
headings in Instrument Serif. It serves the three fonts itself, from
`site/src/assets/fonts/`, so its pages load nothing from another origin. The
app and the disk image contain none of them.

| | |
| --- | --- |
| Fonts | `geist-latin.woff2` (Geist 1.800) and `geist-mono-latin.woff2` (Geist Mono 1.701), variable fonts with a weight axis from 100 to 900, and `instrument-serif-latin.woff2` (Instrument Serif 1.000, regular) |
| Source | [vercel/geist-font](https://github.com/vercel/geist-font) and [Instrument/instrument-serif](https://github.com/Instrument/instrument-serif), as Google Fonts serves them: the latin subset of each, as WOFF2. `site/check.py` holds the pages' text to that subset, plus → and ⌘, which the system font draws |
| Fetched | Checked into the repository. `site/build.py` copies them into the built site and downloads nothing |
| License | SIL Open Font License 1.1, which allows bundling the fonts with software and serving them. None of the three fonts has a Reserved Font Name, so the subsets keep their names. Each font's copyright line and the license text are in `site/src/assets/fonts/OFL-Geist.txt`, `OFL-GeistMono.txt` and `OFL-InstrumentSerif.txt`, which the build copies into the built site beside the fonts |

## Reference-only projects

RotorFS uses the following projects as design references. It contains no
source copied from them.

| Project | Reviewed area | License boundary |
| --- | --- | --- |
| [FSKitBridge](https://github.com/debox-network/FSKitBridge) | FSKit packaging and local protocol structure | Apache-2.0 or MIT; no source imported |
| [GHFS](https://github.com/indragiek/GHFS) | FSKit buffers and registry behavior | MIT; no source imported |
| [CloudMount](https://github.com/ebreen/cloudmount) | Lifecycle and cache invalidation | MIT; no source imported |
| [ds4](https://github.com/antirez/ds4) | SEND/RECV on Thunderbolt RDMA unreliable connection (UC) queue pairs, as in TN3205 | MIT; no source imported |
| [MLX JACCL](https://github.com/ml-explore/mlx/tree/main/mlx/distributed/jaccl) | Queue-pair setup and completion-driven pipelines | MIT; no source imported |

RotorFS uses repositories without a declared license only as architecture
references. It contains no source, comments, tests or distinctive data
structures from them.

Apple
[TN3205](https://developer.apple.com/documentation/technotes/tn3205-low-latency-communication-with-rdma-over-thunderbolt)
is the platform contract for RotorFS RDMA behavior. In particular, RotorFS
treats SEND completion as transport progress, not as an application-level
filesystem commit.
