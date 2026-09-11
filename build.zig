const std = @import("std");

// Header/library strategy (see DEPENDENCIES.md and vendor/VENDOR.md):
// - SDL3: Linux — system package (3.4.14, pkg-config name `sdl3`); headers in
//   the compiler's default system include path. Windows — VENDORED devel zip
//   (vendor/SDL3: headers, SDL3.lib import library, SDL3.dll copied next to
//   nitro.exe by an install step).
// - Vulkan (Linux only): loader from system (libvulkan.so, API 1.4.357);
//   headers VENDORED under vendor/Vulkan-Headers (pinned by hash). The
//   Windows renderer is D3D12 (wave 3); no Vulkan loader is linked there.

// - Lua: Linux — system liblua5.4 (pkg-config lua5.4). Windows — VENDORED
//   5.4.9 sources compiled statically into the module.
// - stb_truetype: vendored single header (vendor/stb), compiled via one C
//   translation unit (src/text/stb_impl.c).
// - tree-sitter + tree-sitter-c: vendored C sources (vendor/tree-sitter,
//   vendor/tree-sitter-c), compiled into coreModule and consumed only by the
//   syntax layer (src/editor/highlight.zig) on its worker thread.
// The headless core (src/{core,buffer,editor,...}, decision #14) stays
// C-free; only the platform shell (SDL3), the renderer, the outline
// extractor (stb) and the syntax layer (tree-sitter) consume C, so the editor
// root module links libc.
// Phase 1 gate (2026-09-04): native linkLibC dies on the LINUX host — GCC
// 16's crt1.o .sframe sections hit an unhandled R_X86_64_PC64 in Zig 0.16.0's
// self-hosted ELF linker (and -flld segfaults). Adopted fix: the default
// target pins glibc 2.43 so Zig substitutes its own bundled glibc instead of
// host crt files (recipe in DEPENDENCIES.md). A -Dtarget/-Dcpu override
// still wins.
// Windows hosts build natively for x86_64-windows-msvc by default; the
// Windows SDK (d3d12.lib/dxgi.lib) provides the system libraries, SDL3 and
// Lua come from vendor/.
/// Lua 5.4.9 core translation units, compiled statically on Windows
/// (lapi..lzio; lua.c, luac.c and onelua.c are the standalone interpreter
/// front ends and are excluded).
const lua_core_sources = [_][]const u8{
    "lapi.c",    "lauxlib.c",  "lbaselib.c", "lcode.c",   "lcorolib.c",
    "lctype.c",  "ldblib.c",   "ldebug.c",   "ldo.c",     "ldump.c",
    "lfunc.c",   "lgc.c",      "linit.c",    "liolib.c",  "llex.c",    "lmathlib.c",
    "lmem.c",    "loadlib.c",  "lobject.c",  "lopcodes.c", "loslib.c",
    "lparser.c", "lstate.c",   "lstring.c",  "lstrlib.c", "ltable.c",
    "ltablib.c", "ltm.c",      "lundump.c",  "lutf8lib.c", "lvm.c",
    "lzio.c",
};

pub fn build(b: *std.Build) void {
    const default_target: std.Target.Query = if (@import("builtin").os.tag == .windows)
        // Native Windows build: msvc ABI, Windows SDK link libraries.
        .{ .abi = .msvc }
    else
        .{
            .os_tag = .linux,
            .abi = .gnu,
            .glibc_version = .{ .major = 2, .minor = 43, .patch = 0 },
        };
    const target = b.standardTargetOptions(.{ .default_target = default_target });
    const optimize = b.standardOptimizeOption(.{});
    const windows = target.result.os.tag == .windows;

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
    if (windows) {
        // sidecar uses kernel32 (Sleep/WriteFile/WaitForSingleObject) and
        // ws2_32 (cancel shutdown) directly; nitro uses kernel32.
        sidecar_module.linkSystemLibrary("kernel32", .{});
        sidecar_module.linkSystemLibrary("ws2_32", .{});
    }
    const sidecar = b.addExecutable(.{
        .name = "sidecar",
        .root_module = sidecar_module,
    });
    b.installArtifact(sidecar);

    // Root test aggregator: one binary containing every src/ module, so
    // `zig build test` picks up all unit tests. Uses the same C configuration
    // as the editor (platform/gpu/text are part of the tree under test), but
    // unit tests never open windows or create GPU devices.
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

    // Windows: SDL3 ships as a runtime DLL; copy the vendored one next to
    // nitro.exe so the installed tree is self-contained.
    if (windows) {
        const copy_sdl3 = b.addInstallFileWithDir(
            b.path("vendor/SDL3/bin/SDL3.dll"),
            .{ .custom = "bin" },
            "SDL3.dll",
        );
        b.getInstallStep().dependOn(&copy_sdl3.step);
    }
}

/// The editor module: pure-Zig headless core + SDL3 platform shell + renderer
/// seam (Vulkan on Linux, D3D12 on Windows) + stb_truetype outline extraction
/// (C interop).
/// Linux recipe per DEPENDENCIES.md (verified on the Linux host): Zig's
/// bundled glibc via the target query, system SDL3 + Vulkan loader, explicit
/// /usr/include + /usr/lib, vendored Vulkan headers + stb + tree-sitter.
/// Windows recipe: vendored SDL3 import library + headers, statically
/// compiled vendored Lua 5.4.9, vendored stb + tree-sitter, Windows SDK
/// system libraries (d3d12, dxgi, user32, gdi32). No Vulkan loader.
fn coreModule(
    b: *std.Build,
    root: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const windows = target.result.os.tag == .windows;
    const mod = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
    });
    mod.link_libc = true;
    if (windows) {
        // Vendored SDL3 (see vendor/VENDOR.md): headers under include/, the
        // MSVC import library under lib/x64/.
        mod.addIncludePath(b.path("vendor/SDL3/include"));
        mod.addLibraryPath(b.path("vendor/SDL3/lib/x64"));
        // Lua 5.4.9 compiled statically; headers laid out as lua5.4/*.h so
        // src/editor/extensions.zig's `@cInclude("lua5.4/lua.h")` resolves
        // unchanged.
        mod.addIncludePath(b.path("vendor/lua-5.4.9/include"));
        const lua_flags = [_][]const u8{"-std=c11"};
        mod.addIncludePath(b.path("vendor/stb"));
        inline for (lua_core_sources) |source| {
            mod.addCSourceFile(.{ .file = b.path("vendor/lua-5.4.9/src/" ++ source), .flags = &lua_flags });
        }
        mod.addIncludePath(b.path("vendor/tree-sitter/lib/include"));
        mod.addIncludePath(b.path("vendor/tree-sitter/lib/src"));
        mod.addIncludePath(b.path("vendor/tree-sitter-c/src"));
        mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter/lib/src/lib.c"), .flags = &.{"-std=gnu11"} });
        mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-c/src/parser.c"), .flags = &.{"-std=gnu11"} });
        mod.addCSourceFile(.{ .file = b.path("src/text/stb_impl.c"), .flags = &.{"-std=c11"} });
        mod.addCSourceFile(.{ .file = b.path("src/editor/lua_budget.c"), .flags = &.{"-std=c11"} });
        mod.linkSystemLibrary("SDL3", .{});
        mod.linkSystemLibrary("kernel32", .{});
        // Windows SDK import libraries: d3d12/dxgi for the wave-3 D3D12
        // renderer, user32/gdi32 for window creation. No Vulkan on Windows.
        mod.linkSystemLibrary("d3d12", .{});
        mod.linkSystemLibrary("dxgi", .{});
        mod.linkSystemLibrary("user32", .{});
        mod.linkSystemLibrary("gdi32", .{});
    } else {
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
    }
    return mod;
}