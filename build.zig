const std = @import("std");
const builtin = @import("builtin");
const sdl3_sources = @import("build_sdl3_sources.zig");

// Header/library strategy (see DEPENDENCIES.md and vendor/VENDOR.md):
// - Linux SDL3: vendored 3.2.16 sources with Wayland + X11; the display
//   libraries are loaded dynamically. Windows SDL3: the official 3.4.14 x64
//   devel package is isolated under vendor/SDL3-windows-3.4.14 and its DLL is
//   installed beside nitro.exe.
// - Lua 5.4.9, stb_truetype, tree-sitter, and all built-in grammars are
//   vendored and compiled into the editor on both operating systems.
// - Vulkan is Linux-only; D3D12 and DXGI are Windows SDK system libraries.
// The headless core stays C-free. Platform, rendering, outlines, syntax, and
// explicit extension calls consume C outside the frame-path contract.

const lua_core_sources = [_][]const u8{
    "lapi.c",     "lauxlib.c", "lbaselib.c", "lcode.c",   "lcorolib.c",
    "lctype.c",   "ldblib.c",  "ldebug.c",   "ldo.c",     "ldump.c",
    "lfunc.c",    "lgc.c",     "linit.c",    "liolib.c",  "llex.c",
    "lmathlib.c", "lmem.c",    "loadlib.c",  "lobject.c", "lopcodes.c",
    "loslib.c",   "lparser.c", "lstate.c",   "lstring.c", "lstrlib.c",
    "ltable.c",   "ltablib.c", "ltm.c",      "lundump.c", "lutf8lib.c",
    "lvm.c",      "lzio.c",
};

pub fn build(b: *std.Build) void {
    // Zig's install manifest can otherwise leave a binary from the previous
    // optimize mode in place. Delete both platform spellings because -Dtarget
    // may differ from the build host.
    const io = b.graph.io;
    for ([_][]const u8{
        "zig-out/bin/nitro",
        "zig-out/bin/sidecar",
        "zig-out/bin/nitro.exe",
        "zig-out/bin/sidecar.exe",
    }) |path| std.Io.Dir.cwd().deleteFile(io, path) catch {};

    // Linux pins glibc 2.43 so Zig substitutes its bundled glibc for this
    // host's GCC-16 crt files. Windows uses Zig's bundled MinGW import
    // libraries, so a native build needs neither Visual Studio nor a Windows
    // SDK installation. Explicit -Dtarget/-Dcpu options still win.
    const default_target: std.Target.Query = if (builtin.os.tag == .windows)
        .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu }
    else
        .{
            .os_tag = .linux,
            .abi = .gnu,
            .glibc_version = .{ .major = 2, .minor = 43, .patch = 0 },
        };
    const target = b.standardTargetOptions(.{ .default_target = default_target });
    const optimize = b.standardOptimizeOption(.{});
    const windows = target.result.os.tag == .windows;
    const native_linux = builtin.os.tag == .linux and target.result.os.tag == .linux and
        target.result.cpu.arch == builtin.cpu.arch;
    const default_prefix = std.mem.eql(u8, b.install_prefix, b.pathFromRoot("zig-out"));
    const system_install = b.option(bool, "system-install", "Install native Linux builds systemwide (uses sudo when needed)") orelse
        (native_linux and default_prefix and b.dest_dir == null and !b.user_input_options.contains("target"));
    const system_prefix = b.option([]const u8, "system-prefix", "System installation prefix") orelse "/usr/local";
    if (system_install and !native_linux) @panic("system-install requires a native Linux target");

    const nitro = b.addExecutable(.{
        .name = "nitro",
        .root_module = coreModule(b, "src/main.zig", target, optimize),
    });
    const install_nitro = b.addInstallArtifact(nitro, .{});
    b.getInstallStep().dependOn(&install_nitro.step);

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
        sidecar_module.linkSystemLibrary("kernel32", .{});
        sidecar_module.linkSystemLibrary("ws2_32", .{});
    }
    const sidecar = b.addExecutable(.{
        .name = "sidecar",
        .root_module = sidecar_module,
    });
    const install_sidecar = b.addInstallArtifact(sidecar, .{});
    b.getInstallStep().dependOn(&install_sidecar.step);

    if (system_install) {
        const install_system = b.addSystemCommand(&.{ "bash", b.pathFromRoot("tools/install-system.sh") });
        install_system.addArtifactArg(nitro);
        install_system.addArtifactArg(sidecar);
        install_system.addArg(system_prefix);
        install_system.stdio = .inherit;
        install_system.has_side_effects = true;
        install_system.step.dependOn(&install_nitro.step);
        install_system.step.dependOn(&install_sidecar.step);
        b.getInstallStep().dependOn(&install_system.step);
    }

    const src_tests = b.addTest(.{
        .root_module = coreModule(b, "src/tests.zig", target, optimize),
    });
    const run_src_tests = b.addRunArtifact(src_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_src_tests.step);

    if (builtin.os.tag == .linux) {
        const test_install = b.addSystemCommand(&.{ "bash", b.pathFromRoot("tools/test-install-system.sh") });
        test_install.stdio = .inherit;
        test_install.has_side_effects = true;
        b.step("test-install", "Verify the system installer in a temporary prefix").dependOn(&test_install.step);
        test_step.dependOn(&test_install.step);
    }

    const sidecar_tests = b.addTest(.{ .root_module = sidecar_module });
    const run_sidecar_tests = b.addRunArtifact(sidecar_tests);
    test_step.dependOn(&run_sidecar_tests.step);

    const font_license = b.addInstallFileWithDir(b.path("vendor/fonts/jetbrains-mono-nerd/OFL.txt"), .{ .custom = "bin" }, "JetBrainsMonoNerdFont-OFL.txt");
    b.getInstallStep().dependOn(&font_license.step);
    if (windows) {
        const copy_sdl3 = b.addInstallFileWithDir(
            b.path("vendor/SDL3-windows-3.4.14/bin/SDL3.dll"),
            .{ .custom = "bin" },
            "SDL3.dll",
        );
        b.getInstallStep().dependOn(&copy_sdl3.step);
    }
}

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
    mod.addImport("bundled_font", b.createModule(.{
        .root_source_file = b.path("vendor/fonts/jetbrains-mono-nerd/font.zig"),
        .target = target,
        .optimize = optimize,
    }));

    if (!windows) {
        mod.addLibraryPath(.{ .cwd_relative = "/usr/lib" });
        mod.addSystemIncludePath(.{ .cwd_relative = "/usr/include" });
        mod.addSystemIncludePath(.{ .cwd_relative = "/usr/include/dbus-1.0" });
        mod.addSystemIncludePath(.{ .cwd_relative = "/usr/lib/dbus-1.0/include" });
        mod.addSystemIncludePath(.{ .cwd_relative = "/usr/lib64/dbus-1.0/include" });
        mod.addIncludePath(b.path("vendor/Vulkan-Headers/include"));
    }

    mod.addIncludePath(b.path("vendor/md4c"));
    mod.addCSourceFile(.{ .file = b.path("vendor/md4c/entity.c"), .flags = &.{"-std=c11"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/md4c/md4c.c"), .flags = &.{"-std=c11"} });
    mod.addIncludePath(b.path("vendor/stb"));
    mod.addIncludePath(b.path("vendor/tree-sitter/lib/include"));
    mod.addIncludePath(b.path("vendor/tree-sitter/lib/src"));
    mod.addIncludePath(b.path("vendor/tree-sitter-c/src"));
    mod.addIncludePath(b.path("vendor/tree-sitter-cpp/src"));
    mod.addIncludePath(b.path("vendor/tree-sitter-python/src"));
    mod.addIncludePath(b.path("vendor/tree-sitter-scheme"));
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter/lib/src/lib.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-c/src/parser.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-cpp/src/parser.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-cpp/src/scanner.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-python/src/parser.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-python/src/scanner.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("vendor/tree-sitter-scheme/parser.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("src/editor/clojure_parser.c"), .flags = &.{"-std=gnu11"} });
    mod.addCSourceFile(.{ .file = b.path("src/text/stb_impl.c"), .flags = &.{"-std=c11"} });
    mod.addCSourceFile(.{ .file = b.path("src/editor/notebook_png.c"), .flags = &.{"-std=c11"} });
    mod.addCSourceFile(.{ .file = b.path("src/editor/lua_budget.c"), .flags = &.{"-std=c11"} });

    mod.addIncludePath(b.path("vendor/lua54/src"));
    const lua_flags: []const []const u8 = if (windows)
        &.{"-std=c11"}
    else
        &.{ "-std=c11", "-DLUA_USE_LINUX" };
    mod.addCSourceFiles(.{
        .root = b.path("vendor/lua54/src"),
        .files = &lua_core_sources,
        .flags = lua_flags,
    });

    if (windows) {
        mod.addIncludePath(b.path("vendor/SDL3-windows-3.4.14/include"));
        mod.addLibraryPath(b.path("vendor/SDL3-windows-3.4.14/lib/x64"));
        mod.linkSystemLibrary("SDL3", .{});
        mod.linkSystemLibrary("kernel32", .{});
        mod.linkSystemLibrary("d3d12", .{});
        mod.linkSystemLibrary("dxgi", .{});
        mod.linkSystemLibrary("user32", .{});
        mod.linkSystemLibrary("gdi32", .{});
    } else {
        mod.addIncludePath(b.path("vendor/SDL3/build_config"));
        mod.addIncludePath(b.path("vendor/SDL3/include"));
        mod.addIncludePath(b.path("vendor/SDL3/src"));
        mod.addIncludePath(b.path("vendor/SDL3/wayland-generated"));
        mod.addCSourceFiles(.{
            .root = b.path("."),
            .files = &sdl3_sources.sources,
            .flags = &.{ "-std=c11", "-fno-strict-aliasing", "-fvisibility=hidden", "-DUSING_GENERATED_CONFIG_H" },
        });
    }
    return mod;
}
