const std = @import("std");

// Header/library strategy (see DEPENDENCIES.md):
// - SDL3: system package (3.4.14, pkg-config name `sdl3`); headers in the
//   compiler's default system include path.
// - Vulkan: loader from system (libvulkan.so, API 1.4.357); headers VENDORED
//   under vendor/Vulkan-Headers (pinned by hash, see vendor/VENDOR.md).
// - stb_truetype: vendored single header (vendor/stb), compiled via one C
//   translation unit (src/text/stb_impl.c).
// - tree-sitter + tree-sitter-c: vendored C sources (vendor/tree-sitter,
//   vendor/tree-sitter-c), compiled into coreModule and consumed only by the
//   syntax layer (src/editor/highlight.zig) on its worker thread.
// The headless core (src/{core,buffer,editor,...}, decision #14) stays
// C-free; only the platform shell (SDL3), the renderer (Vulkan), the outline
// extractor (stb) and the syntax layer (tree-sitter) consume C, so the editor
// root module links libc.
// Phase 1 gate (2026-09-04): native linkLibC dies on this host — GCC 16's
// crt1.o .sframe sections hit an unhandled R_X86_64_PC64 in Zig 0.16.0's
// self-hosted ELF linker (and -flld segfaults). Adopted fix: the default
// target pins glibc 2.43 so Zig substitutes its own bundled glibc instead of
// host crt files (recipe in DEPENDENCIES.md). A -Dtarget/-Dcpu override
// still wins.

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{
        .os_tag = .linux,
        .abi = .gnu,
        .glibc_version = .{ .major = 2, .minor = 43, .patch = 0 },
    } });
    const optimize = b.standardOptimizeOption(.{});

    const nitro = b.addExecutable(.{
        .name = "nitro",
        .root_module = coreModule(b, "src/main.zig", target, optimize),
    });
    b.installArtifact(nitro);

    // AI sidecar (Phase 4): pure Zig, no C dependencies by design. The
    // versioned editor↔sidecar wire schema is one comptime-imported module
    // (Core Decision #9): `ai` is built from src/ai/root.zig and imported by
    // the sidecar sources as `@import("ai")` — the editor tree pulls in the
    // same file through src/tests.zig, so the protocol has exactly one
    // definition.
    const ai_module = b.createModule(.{
        .root_source_file = b.path("src/ai/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const sidecar_module = b.createModule(.{
        .root_source_file = b.path("sidecar/src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    sidecar_module.addImport("ai", ai_module);
    const sidecar = b.addExecutable(.{
        .name = "sidecar",
        .root_module = sidecar_module,
    });
    b.installArtifact(sidecar);

    // Root test aggregator: one binary containing every src/ module, so
    // `zig build test` picks up all unit tests. Uses the same C configuration
    // as the editor (platform/gpu/text are part of the tree under test), but
    // unit tests never open windows or create Vulkan devices.
    const src_tests = b.addTest(.{
        .root_module = coreModule(b, "src/tests.zig", target, optimize),
    });
    const run_src_tests = b.addRunArtifact(src_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_src_tests.step);
    // Sidecar tests: the sidecar module root pulls in session/provider/sse/
    // keys (whose tests use a local in-process HTTP server on 127.0.0.1:0 —
    // offline, deterministic) plus the shared `ai` protocol tests.
    const sidecar_tests = b.addTest(.{ .root_module = sidecar_module });
    const run_sidecar_tests = b.addRunArtifact(sidecar_tests);
    test_step.dependOn(&run_sidecar_tests.step);
}

/// The editor module: pure-Zig headless core + SDL3 platform shell + raw
/// Vulkan renderer + stb_truetype outline extraction (C interop).
/// Linker recipe per DEPENDENCIES.md (verified on this host): Zig's bundled
/// glibc via the target query, system SDL3 + Vulkan loader, explicit
/// /usr/include + /usr/lib (the zig cross-target search path does not include
/// them by default), vendored Vulkan headers + stb.
fn coreModule(
    b: *std.Build,
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
    });
    mod.link_libc = true;
    mod.addLibraryPath(.{ .cwd_relative = "/usr/lib" });
    mod.addSystemIncludePath(.{ .cwd_relative = "/usr/include" });
    mod.addIncludePath(b.path("vendor/Vulkan-Headers/include"));
    mod.addIncludePath(b.path("vendor/stb"));
    mod.addIncludePath(b.path("vendor/tree-sitter/lib/include"));
    mod.addIncludePath(b.path("vendor/tree-sitter/lib/src"));
    mod.addIncludePath(b.path("vendor/tree-sitter-c/src"));
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter/lib/src/lib.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-c/src/parser.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("src/text/stb_impl.c"), .flags = &.{"-std=c11"} });
    mod.addCSourceFile(.{ .file = b.path("src/editor/lua_budget.c"), .flags = &.{"-std=c11"} });
    mod.linkSystemLibrary("SDL3", .{});
    mod.linkSystemLibrary("lua5.4", .{});
    mod.linkSystemLibrary("vulkan", .{});
    return mod;
}
