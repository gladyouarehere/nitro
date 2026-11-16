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
    // Linux pins the host's own glibc so Zig substitutes its bundled glibc for
    // the host's GCC-16 crt files without requiring symbols the host lacks.
    // Windows uses Zig's bundled MinGW import libraries, so a native build
    // needs neither Visual Studio nor a Windows SDK installation. Explicit
    // -Dtarget/-Dcpu options still win.
    const host = b.graph.host.result;
    const default_target: std.Target.Query = if (builtin.os.tag == .windows)
        .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu }
    else
        .{
            .os_tag = .linux,
            .abi = .gnu,
            .glibc_version = if (builtin.os.tag == .linux and host.abi == .gnu and host.os.version_range.linux.glibc.major >= 2)
                host.os.version_range.linux.glibc
            else
                std.SemanticVersion{ .major = 2, .minor = 43, .patch = 0 },
        };
    const target = b.standardTargetOptions(.{ .default_target = default_target });
    const optimize = b.standardOptimizeOption(.{});
    const windows = target.result.os.tag == .windows;
    const native_linux = builtin.os.tag == .linux and target.result.os.tag == .linux and
        target.result.cpu.arch == builtin.cpu.arch;
    // Zig 0.17 resolves --prefix and DESTDIR in the maker process. Defer the
    // automatic-install prefix check to the installer, using lazy path args.
    const system_install_option = b.option(bool, "system-install", "Install native Linux builds systemwide (uses sudo when needed)");
    const system_install = system_install_option orelse
        (native_linux and !b.user_input_options.contains("target"));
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
        const install_system = b.addSystemCommand(&.{"bash"});
        install_system.addFileArg(b.path("tools/install-system.sh"));
        if (system_install_option == null) {
            install_system.addArg("--if-default-prefix");
            install_system.addDirectoryArg(.{ .relative = .{ .base = .install_prefix } });
            install_system.addDirectoryArg(b.path("zig-out"));
        }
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
        // Real C/C++ binaries with PIE, RELRO/NOW, stack protector, fortify,
        // stripped and non-PIE variants. Built once by the test dependency;
        // the test process receives the artifact directory in its environment.
        const fixture_root = b.pathJoin(&.{
            b.root.root_dir.path orelse ".",
            ".zig-cache",
            "re-fixtures",
        });
        const build_fixtures = b.addSystemCommand(&.{"bash"});
        build_fixtures.addFileArg(b.path("tools/reverse/build-fixtures.sh"));
        build_fixtures.addArg(b.graph.zig_exe);
        build_fixtures.addArg(fixture_root);
        build_fixtures.has_side_effects = true;
        build_fixtures.stdio = .inherit;
        run_src_tests.step.dependOn(&build_fixtures.step);
        test_step.dependOn(&build_fixtures.step);
        run_src_tests.setEnvironmentVariable("NITRO_RE_FIXTURES", fixture_root);
    }

    if (builtin.os.tag == .linux) {
        const test_install = b.addSystemCommand(&.{"bash"});
        test_install.addFileArg(b.path("tools/test-install-system.sh"));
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
    optimize: std.lang.Optimize,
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
        // dbus keeps its arch-dependent header beside that architecture's
        // libraries: /usr/lib on Arch, /usr/lib64 on Fedora, and a multiarch
        // directory such as /usr/lib/x86_64-linux-gnu on Debian/Ubuntu.
        for ([_][]const u8{ "/usr/lib/dbus-1.0/include", "/usr/lib64/dbus-1.0/include" }) |dir|
            mod.addSystemIncludePath(.{ .cwd_relative = dir });
        const io = b.graph.io;
        if (std.Io.Dir.openDirAbsolute(io, "/usr/lib", .{ .iterate = true })) |lib| {
            defer lib.close(io);
            var it = lib.iterate();
            while (it.next(io) catch null) |entry| {
                if (entry.kind != .directory or std.mem.indexOf(u8, entry.name, "linux-gnu") == null) continue;
                const dbus = std.fmt.allocPrint(b.allocator, "/usr/lib/{s}/dbus-1.0/include", .{entry.name}) catch continue;
                std.Io.Dir.accessAbsolute(io, dbus, .{}) catch continue;
                mod.addSystemIncludePath(.{ .cwd_relative = dbus });
            }
        } else |_| {}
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
    // Zig 0.17 removed @cImport. Translate headers as explicit build inputs
    // and share each generated module across all of its Zig consumers.
    addCBindings(b, mod, "c_sdl", if (windows)
        "#define SIZE_MAX ((size_t)-1)\n#include <SDL3/SDL.h>\n"
    else
        "#define SIZE_MAX ((size_t)-1)\n#include <SDL3/SDL.h>\n#include <SDL3/SDL_vulkan.h>\n");
    addCBindings(b, mod, "c_markdown", "#include <md4c.h>\n#include <entity.h>\n");
    addCBindings(b, mod, "c_lua", "#include <lua.h>\n#include <lauxlib.h>\n#include <lualib.h>\n");
    addCBindings(b, mod, "c_tree_sitter", "#include <tree_sitter/api.h>\n");
    addCBindings(b, mod, "c_stb", "#include <stb_truetype.h>\n");
    addCBindings(b, mod, "c_time", "#include <time.h>\n");
    if (!windows) {
        addCBindings(b, mod, "c_vulkan", "#include <time.h>\n#include <vulkan/vulkan.h>\n");
        addCBindings(b, mod, "c_terminal", "#define _GNU_SOURCE 1\n#include <errno.h>\n#include <fcntl.h>\n" ++
            "#include <signal.h>\n#include <sys/ioctl.h>\n#include <sys/wait.h>\n" ++
            "#include <stdlib.h>\n#include <unistd.h>\n");
        // Mode tabs park whole programs on their own stacks; Linux uses the
        // POSIX context switch and is the only platform that enables them.
        addCBindings(b, mod, "c_ucontext", "#define _XOPEN_SOURCE 700\n#include <ucontext.h>\n");
    }
    return mod;
}

fn addCBindings(b: *std.Build, mod: *std.Build.Module, name: []const u8, header: []const u8) void {
    const translate = b.addTranslateC(.{
        .root_source_file = b.addWriteFiles().add(b.fmt("{s}.h", .{name}), header),
        .target = mod.resolved_target.?,
        .optimize = mod.optimize.?,
    });
    for (mod.include_dirs.items) |include| switch (include) {
        .path => |path| translate.addIncludePath(path),
        .path_system => |path| translate.addSystemIncludePath(path),
        else => unreachable,
    };
    mod.addImport(name, translate.createModule());
}
