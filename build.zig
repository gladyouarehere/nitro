const std = @import("std");
const sdl3_sources = @import("build_sdl3_sources.zig");

// Header/library strategy (see DEPENDENCIES.md):
// - SDL3: system package (3.4.14, pkg-config name `sdl3`); headers in the
//   compiler's default system include path.
// - Lua 5.4: vendored runtime sources (vendor/lua54/src), compiled into the
//   editor with LUA_USE_LINUX; no system Lua library is required.
// - Vulkan: loader from system (libvulkan.so, API 1.4.357); headers VENDORED
//   under vendor/Vulkan-Headers (pinned by hash, see vendor/VENDOR.md).
// - stb_truetype: vendored single header (vendor/stb), compiled via one C
//   translation unit (src/text/stb_impl.c).
// - tree-sitter + C/Python/Scheme/Clojure grammars: vendored C sources
//   compiled into coreModule and consumed only by the syntax layer
//   (src/editor/highlight.zig) on its worker thread.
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
    // Stale-install guard (2026-09-11): zig's install step trusts its manifest
    // ("this artifact digest is already installed"), not what physically sits
    // in zig-out — so switching Debug <-> ReleaseFast could leave the previous
    // mode's binary in place while the step believed itself current, and
    // scripted smokes then exercised old code (cost the 2026-09-10 session an
    // hour; see PROGRESS.md). Removing the destinations at configure time
    // makes every build copy fresh; the copy is a few MiB, negligible next to
    // compilation. Note `zig build test` therefore leaves zig-out/bin empty —
    // build before launching, which every documented command sequence does.
    const io = b.graph.io;
    std.Io.Dir.cwd().deleteFile(io, "zig-out/bin/nitro") catch {};
    std.Io.Dir.cwd().deleteFile(io, "zig-out/bin/sidecar") catch {};
    // Musl-static was measured and rejected (2026-09-09): Zig's bundled musl
    // compiles dlopen out of static binaries ("Dynamic loading not
    // supported"), and a Vulkan ICD is a dlopened shared object by spec — so
    // a fully static GPU-capable binary is impossible on this toolchain. The
    // glibc 2.43 pin keeps Zig substituting its bundled glibc for host crt
    // files while the host dynamic loader (which every Linux has) resolves
    // libc/libm; everything else is dlopened at runtime.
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
    mod.addSystemIncludePath(.{ .cwd_relative = "/usr/include/dbus-1.0" });
    mod.addSystemIncludePath(.{ .cwd_relative = "/usr/lib/dbus-1.0/include" });
    mod.addIncludePath(b.path("vendor/tree-sitter-scheme"));
    mod.addIncludePath(b.path("vendor/Vulkan-Headers/include"));
    mod.addIncludePath(b.path("vendor/stb"));
    mod.addIncludePath(b.path("vendor/tree-sitter/lib/include"));
    mod.addIncludePath(b.path("vendor/tree-sitter/lib/src"));
    mod.addIncludePath(b.path("vendor/tree-sitter-c/src"));
    mod.addIncludePath(b.path("vendor/tree-sitter-python/src"));
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter/lib/src/lib.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-c/src/parser.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-scheme/parser.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-python/src/parser.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-python/src/scanner.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{
        .file = b.path("src/editor/clojure_parser.c"),
        .flags = &.{"-std=gnu11"},
    });
    mod.addCSourceFile(.{ .file = b.path("src/text/stb_impl.c"), .flags = &.{"-std=c11"} });
    // Vendored Lua 5.4 runtime: compiled into the editor (no liblua5.4.so).
    mod.addCSourceFile(.{ .file = b.path("src/editor/lua_budget.c"), .flags = &.{"-std=c11"} });
    mod.addIncludePath(b.path("vendor/lua54/src"));
    mod.addCSourceFiles(.{
        .root = b.path("vendor/lua54/src"),
        .files = &.{
            "lapi.c",     "lauxlib.c", "lbaselib.c", "lcode.c",   "lcorolib.c",
            "lctype.c",   "ldblib.c",  "ldebug.c",   "ldo.c",     "ldump.c",
            "lfunc.c",    "lgc.c",     "linit.c",    "liolib.c",  "llex.c",
            "lmathlib.c", "lmem.c",    "loadlib.c",  "lobject.c", "lopcodes.c",
            "loslib.c",   "lparser.c", "lstate.c",   "lstring.c", "lstrlib.c",
            "ltable.c",   "ltablib.c", "ltm.c",      "lundump.c", "lutf8lib.c",
            "lvm.c",      "lzio.c",
        },
        .flags = &.{ "-std=c11", "-DLUA_USE_LINUX" },
    });
    // Vendored SDL3 3.2.16 (see vendor/VENDOR.md): Wayland video only, audio/
    // joystick/haptic disabled to their dummy drivers, libwayland-client and
    // xkbcommon dlopened at runtime via SDL_WAYLAND_SHARED. The generated
    // SDL_build_config.h and the 22 wayland protocol translations are
    // committed alongside the source tree.
    mod.addIncludePath(b.path("vendor/SDL3/build_config"));
    mod.addIncludePath(b.path("vendor/SDL3/include"));
    mod.addIncludePath(b.path("vendor/SDL3/src"));
    mod.addIncludePath(b.path("vendor/SDL3/wayland-generated"));
    mod.addCSourceFiles(.{
        .root = b.path("."),
        .files = &sdl3_sources.sources,
        .flags = &.{ "-std=c11", "-fno-strict-aliasing", "-fvisibility=hidden", "-DUSING_GENERATED_CONFIG_H" },
    });
    return mod;
}
