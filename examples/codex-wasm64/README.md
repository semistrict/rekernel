# Patches for wasm64 Rust

`nix/mkRustWasm64.nix` applies `patches/rust-std` to the std of the Rust release that `nix/rustToolchain.nix` pins, and the queues named after a crate to the versions of it that a program vendors, all with no fuzz.
`flake.nix` hands it `patches/codex` as the patches of the program itself, which Nix applies with `patch`'s usual fuzz.
It makes the changes of `patches/rustix` and `patches/backtrace` with replacements of its own, as those crates come in many versions.
Each directory of `patches/` is a queue: `series` lists its patches in order, and `patches.sh` applies and exports it.

The `rust-std` and `libc` queues are written so that another project can take single patches from them.
They hold for a target whose families are only `unix`, as rekernel's is, and for one that is of `unix` and `wasm`.
Either needs the `atomics` target feature.

| Patch | Applies to (`-p1`) | Programs run from files | Programs fused into the kernel |
| --- | --- | --- | --- |
| `patches/libc/0001` | the libc crate, 0.2.186 to 0.2.191 | yes | yes |
| `patches/libc/0002` | the same, after 0001 | yes | if their musl has `__syscall_longs()` and `__prctl_longs()` (unkernel eb70f43 and later) |
| `patches/rust-std/0001` | `library/` of rust-src | yes | yes |
| `patches/rust-std/0002` | `library/` | yes | yes |
| `patches/rust-std/0003` | `library/` | no effect on rekernel's target | if the target is of the `wasm` family too |
| `patches/rust-std/0004` | `library/` | yes | no: it is for programs that cannot `fork()` |

std's own copy of the libc crate is `library/vendor/libc-VERSION`.
Its `.cargo-checksum.json`, as that of any patched crate, needs its `files` emptied.

`libc/0002` makes `syscall()` and `prctl()` take every argument as a long, for std and for every other crate.
Without it, code that passes an `int` to `syscall()` needs a cast of its own.

The libc crate has to be told that musl is 1.2 or later: `--cfg=libc_unstable_musl_v1_2` in `RUSTFLAGS` from 0.2.190, `--cfg=libc_unstable_musl_v1_2_3` for 0.2.189, and `RUST_LIBC_UNSTABLE_MUSL_V1_2_3=1` in the environment for 0.2.186.

## Updating Rust

1. Change the version and the hashes in `nix/rustToolchain.nix`.
2. In a copy of the new `library/`: `patches.sh apply rust-std DIR`, resolve what conflicts, `patches.sh export rust-std DIR`. The same for `libc`, in the new `library/vendor/libc-VERSION`.
3. `patches.sh verify libc DIR` with the version of the libc crate that `codex` locks too.
4. `nix build .#codex`, and `test/e2e/codex-guest.test.ts` with it.

## License

The patches in `patches/rust-std` and `patches/libc` are licensed as Rust is, under `MIT OR Apache-2.0` ([LICENSE-MIT](LICENSE-MIT), [LICENSE-APACHE](LICENSE-APACHE)), and each says so in its message.
Keep that line in the message of a patch added to either queue.
Everything else here is under rekernel's own license.
