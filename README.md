# rekernel

Build and run **pure-Wasm64 SMP sandboxed Linux 7.3 unikernels** and
**persistent real-disk containers** on **macOS** and **Linux** using **Nix** as
the declarative build interface and a native **Zig 0.17.1** CLI (`rekernel`) as
the sealer and container runtime — zero Docker/VM daemon, zero ARM emulation,
zero JIT, and zero Node.js dependency.

## Declarative Unikernels with Nix

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rekernel.url = "github:semistrict/rekernel";
  };

  outputs = { self, nixpkgs, rekernel }:
    let
      system = "aarch64-darwin"; # or "x86_64-linux" / "aarch64-linux"
      kitDir = /path/to/unikernel-smp;
      pkgsWasm64 = rekernel.lib.${system}.mkUnikernelPkgs { inherit kitDir; };
      pg = pkgsWasm64.postgresql_17;
    in {
      packages.${system}.default = rekernel.lib.${system}.mkUnikernel {
        name = "postgres-unikernel";
        inherit kitDir;
        apps = [
          { name = "postgres"; pkg = pg; bin = "postgres"; }
          { name = "initdb";   pkg = pg; bin = "initdb"; }
        ];
        assets = {
          "/usr/share/postgresql" = "${pg}/share/postgresql";
        };
        env = { PGDATA = "/var/lib/postgresql/data"; };
        ports = [ "5432:5432" ];
        entrypoint = [ "/usr/bin/postgres" ];
        cmd = [ "-D" "/var/lib/postgresql/data" ];
        memoryMiB = 256;
      };
    };
}
```

Build with `nix build` (or `rekernel build`) and run directly — the host OS
sandbox (macOS Seatbelt / Linux `seccomp-bpf`) is unconditionally enforced on
every boot, with full multi-process SMP (`--cpus`):

```sh
./result/bin/postgres-unikernel --cpus 16
```

## Direct CLI Sealing (`rekernel seal`)

```sh
zig build -Doptimize=ReleaseSafe
zig build test

./zig-out/bin/rekernel seal \
  --kit /path/to/unikernel-smp \
  --app hello=examples/hello/hello.c \
  -e GREET_WHO=wasm64 \
  --entrypoint /usr/bin/hello \
  -o build/hello-unikernel

./build/hello-unikernel --cpus 4
```

## Real-Disk Persistent Containers (`run` / `exec` / `stop` / `start`)

```sh
# Create a sparse ext2/ext4 volume (pure Zig, no mkfs.ext4 required)
rekernel mkdisk vol.img --size 256 --label pgdata

# Start a detached container backed by persistent ext4 disks & exposed ports
rekernel run -d --name pg --cpus 16 -p 5432:5432 --disk vol.img ./result/bin/postgres-unikernel

# Inspect, exec, stop (flushes disk), restart, and remove
rekernel ps
rekernel exec pg /usr/bin/initdb -D /var/lib/postgresql/data
rekernel stop pg
rekernel start pg
rekernel rm -f pg
```

## Host-File FS-DAX (`--dax` + XFS `-o dax=always`)

Attach host disk images directly into Wasm64 linear memory at `>= 4 GiB` via
`MAP_SHARED` (`kwdax0`, `kwdax1`, ...) so guest XFS mounts (`mount -o dax=always
/dev/kwdax0 /mnt`) bypass the guest page cache completely and share physical host
file pages across concurrent `rekernel` processes with zero per-process RAM
duplication:

```sh
./result/bin/my-unikernel --cpus 4 --mem 256 --dax data.xfs        # read-write
./result/bin/my-unikernel --cpus 4 --mem 256 --dax shared.xfs:ro   # shared read-only
```

## Custom Guest Kernel Patches (`mkKernelKit` / `patch-kernel`)

Downstream projects can apply custom guest Linux 7.3 patches and Kconfig
overrides declaratively in Nix without modifying `rekernel`:

```nix
customKit = rekernel.lib.${system}.mkKernelKit {
  name = "custom-kernel-kit";
  linuxSrc = ./path/to/linux-7.3-wasm;
  baseKitDir = /path/to/unikernel-smp; # reuses sysroot/ and uctors.o
  extraPatches = [
    ./kernel-patches/0001-custom-driver.patch
    ./kernel-patches/0002-custom-dax.patch
  ];
  extraConfig = {
    CONFIG_MY_DRIVER = "y";
  };
  extraConfigFragments = [ ./kernel-patches/extra.config ];
};

packages.${system}.default = rekernel.lib.${system}.mkUnikernel {
  name = "my-app";
  kitDir = customKit;
  apps = [ ... ];
};
```

Or directly from the CLI against a local Linux source tree:

```sh
rekernel patch-kernel /path/to/linux-7.3-wasm \
  --extra-patch ./kernel-patches/ \
  --extra-config CONFIG_MY_DRIVER=y \
  --extra-config ./kernel-patches/extra.config
```

## Security Model

See [SECURITY.md](SECURITY.md): **Wasm64 AOT SFI (`wasm2c`) + Typed CFI + Zero
JIT + Process-Split SMP COW `fork()` + Host OS Sandbox (macOS Seatbelt / Linux
`seccomp-bpf`)**.
