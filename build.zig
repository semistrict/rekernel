// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 rekernel contributors

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const tsan = b.option(bool, "tsan", "Enable ThreadSanitizer race detection") orelse false;

    const host_wire_mod = b.createModule(.{
        .root_source_file = b.path("runtime/host_wire.zig"),
        .target = target,
        .optimize = optimize,
    });
    const a64_aot_mod = b.createModule(.{
        .root_source_file = b.path("runtime/a64_aot.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = tsan,
        .imports = &.{
            .{ .name = "host_wire", .module = host_wire_mod },
            .{ .name = "a64_aot", .module = a64_aot_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "rekernel",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run the rekernel CLI");
    run_step.dependOn(&run_cmd.step);

    const a64_step_mod = b.createModule(.{
        .root_source_file = b.path("runtime/a64_step.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const display_wire_mod = b.createModule(.{
        .root_source_file = b.path("runtime/display_wire.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const kwnet_mod = b.createModule(.{
        .root_source_file = b.path("runtime/kwnet_broker.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const jit_canon_mod = b.createModule(.{
        .root_source_file = b.path("runtime/jit_canon.zig"),
        .target = target,
        .optimize = optimize,
    });

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = tsan,
            .imports = &.{
                .{ .name = "host_wire", .module = host_wire_mod },
                .{ .name = "a64_aot", .module = a64_aot_mod },
            },
        }),
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);

    const jit_canon_tests = b.addTest(.{
        .root_module = jit_canon_mod,
    });
    const run_jit_canon_tests = b.addRunArtifact(jit_canon_tests);

    const cmdline_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("runtime/cmdline.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_cmdline_tests = b.addRunArtifact(cmdline_tests);

    const fibers_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("runtime/fibers.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_fibers_tests = b.addRunArtifact(fibers_tests);

    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/fuzz_tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .sanitize_thread = tsan,
        .imports = &.{
            .{ .name = "a64_aot", .module = a64_aot_mod },
            .{ .name = "a64_step", .module = a64_step_mod },
            .{ .name = "display_wire", .module = display_wire_mod },
            .{ .name = "kwnet_broker", .module = kwnet_mod },
            .{ .name = "jit_canon", .module = jit_canon_mod },
        },
    });

    const fuzz_tests = b.addTest(.{
        .root_module = fuzz_mod,
    });
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);

    const test_step = b.step("test", "Run rekernel unit tests and fuzz corpus replay");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_jit_canon_tests.step);
    test_step.dependOn(&run_cmdline_tests.step);
    test_step.dependOn(&run_fibers_tests.step);
    test_step.dependOn(&run_fuzz_tests.step);

    // Individual coverage-guided fuzz targets so `zig build fuzz --fuzz=50K`
    // fuzzes EVERY parser/codec in parallel (Zig runs one std.testing.fuzz per
    // test binary invocation).
    const fuzz_filter = b.option([]const u8, "fuzz-filter", "Run only matching fuzz target(s)");
    const fuzz_target_names = [_][]const u8{
        "fuzz spec manifest",
        "fuzz cpio reader",
        "fuzz wasm binary",
        "fuzz relocatable wasm64",
        "fuzz LZ4 differential",
        "fuzz host wire",
        "fuzz XFS template",
        "fuzz a64 elf lifter",
        "fuzz jit canonicalizer",
    };
    const fuzz_step = b.step("fuzz", "Run all coverage-guided Zig fuzz targets (pass --fuzz or --fuzz=50K)");
    var prev_fuzz: ?*std.Build.Step = null;
    for (fuzz_target_names) |fname| {
        if (fuzz_filter) |flt| {
            if (std.mem.indexOf(u8, fname, flt) == null) continue;
        }
        const ft = b.addTest(.{
            .root_module = fuzz_mod,
            .filters = &.{fname},
            .use_llvm = true,
        });
        const run_ft = b.addRunArtifact(ft);
        // Chain sequentially so Zig 0.17.1's fuzzer cache directory isn't raced by parallel runners.
        if (prev_fuzz) |p| run_ft.step.dependOn(p);
        prev_fuzz = &run_ft.step;
        fuzz_step.dependOn(&run_ft.step);
    }

    const tsan_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = true,
            .imports = &.{
                .{ .name = "host_wire", .module = host_wire_mod },
                .{ .name = "a64_aot", .module = a64_aot_mod },
            },
        }),
    });
    const run_tsan_tests = b.addRunArtifact(tsan_tests);
    const test_tsan_step = b.step("test-tsan", "Run rekernel unit tests with ThreadSanitizer");
    test_tsan_step.dependOn(&run_tsan_tests.step);
}
