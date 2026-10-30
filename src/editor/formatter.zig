//! editor/formatter — bounded stdin/stdout formatters for save/format commands.
//!
//! Formatters run only on explicit save/format commands, never while drawing or handling an
//! ordinary keystroke. They receive the current buffer on stdin and return the
//! complete replacement on stdout, so a failed formatter cannot partially write
//! the source file.
const std = @import("std");
const python_tools = @import("python_tools.zig");

const max_output_bytes: usize = 16 * 1024 * 1024;

pub const Error = error{
    UnsupportedLanguage,
    FormatterNotFound,
    FormatterFailed,
    FormatterOutputTooLarge,
};

pub const Result = struct {
    bytes: []u8,
    formatter: []const u8,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        self.* = undefined;
    }
};

const Candidate = struct {
    program: []const u8,
    name: []const u8,
    args: []const []const u8,
};

/// Runs the first available formatter for `path` over `source`.
///
/// C/C++ uses clang-format, Python prefers Ruff and falls back to Black, and
/// Rust uses rustfmt. The formatter receives the basename through its filename
/// argument so project/editor configuration can select the correct language.
pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    source: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !Result {
    return runWithTabWidth(allocator, io, path, source, environ_map, 4);
}

/// Formatting and editing share literal tabs and the configured display width.
/// Other clang-format options continue to inherit the project's style file.
pub fn runWithTabWidth(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    source: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    tab_width: u8,
) !Result {
    // Whole-file Python formatters may rewrite structural percent markers and
    // trailing cell newlines. Explicit notebook save preserves these bytes.
    if (hasExtension(path, &.{ ".py", ".pyi", ".ipynb" }) and
        @import("notebook_lsp.zig").needsProjection(path, source)) return Error.UnsupportedLanguage;
    var style_storage: [160]u8 = undefined;
    var args: [4][]const u8 = undefined;
    var candidates: [2]Candidate = undefined;
    var count: usize = 0;
    var owned_ruff: ?[:0]u8 = null;
    var owned_black: ?[:0]u8 = null;
    defer if (owned_ruff) |owned_path| allocator.free(owned_path);
    defer if (owned_black) |owned_path| allocator.free(owned_path);

    if (hasExtension(path, &.{ ".c", ".h", ".cc", ".cpp", ".cxx", ".c++", ".hpp", ".hh", ".hxx", ".h++", ".cppm", ".ixx", ".ipp", ".tpp", ".inl" })) {
        args[0] = "--assume-filename";
        args[1] = path;
        const width = std.math.clamp(tab_width, 1, 16);
        args[2] = try std.fmt.bufPrint(&style_storage, "--style={{BasedOnStyle: InheritParentConfig, UseTab: ForIndentation, IndentWidth: {d}, TabWidth: {d}}}", .{ width, width });
        candidates[0] = .{ .program = "clang-format", .name = "clang-format", .args = args[0..3] };
        count = 1;
    } else if (hasExtension(path, &.{ ".py", ".pyi" })) {
        args[0] = "format";
        args[1] = "--stdin-filename";
        args[2] = path;
        args[3] = "-";
        owned_ruff = python_tools.findFormatter(allocator, "ruff") catch null;
        owned_black = python_tools.findFormatter(allocator, "black") catch null;
        candidates[0] = .{ .program = if (owned_ruff) |program| program else "ruff", .name = "ruff", .args = args[0..4] };
        candidates[1] = .{ .program = if (owned_black) |program| program else "black", .name = "black", .args = args[1..4] };
        count = 2;
    } else if (hasExtension(path, &.{".rs"})) {
        args[0] = "--emit";
        args[1] = "stdout";
        args[2] = "--edition";
        args[3] = "2021";
        candidates[0] = .{ .program = "rustfmt", .name = "rustfmt", .args = args[0..4] };
        count = 1;
    } else {
        return Error.UnsupportedLanguage;
    }

    var saw_candidate = false;
    for (candidates[0..count]) |candidate| {
        var argv: [5][]const u8 = undefined;
        argv[0] = candidate.program;
        @memcpy(argv[1 .. 1 + candidate.args.len], candidate.args);
        const child = std.process.spawn(io, .{
            .argv = argv[0 .. 1 + candidate.args.len],
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .environ_map = environ_map,
        }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        saw_candidate = true;
        var process = child;
        defer process.kill(io);

        var input_storage: [4096]u8 = undefined;
        var input = process.stdin.?.writerStreaming(io, &input_storage);
        try input.interface.writeAll(source);
        try input.interface.flush();
        process.stdin.?.close(io);
        process.stdin = null;

        var reader_storage: [8192]u8 = undefined;
        var chunk: [8192]u8 = undefined;
        var reader = process.stdout.?.readerStreaming(io, &reader_storage);
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(allocator);
        while (true) {
            const n = reader.interface.readSliceShort(&chunk) catch |err| return err;
            if (n == 0) break;
            if (output.items.len > max_output_bytes -| n) return Error.FormatterOutputTooLarge;
            try output.appendSlice(allocator, chunk[0..n]);
        }
        process.stdout.?.close(io);
        process.stdout = null;
        const term = try process.wait(io);
        switch (term) {
            .exited => |code| if (code != 0) return Error.FormatterFailed,
            else => return Error.FormatterFailed,
        }
        if (!std.unicode.utf8ValidateSlice(output.items)) return error.InvalidUtf8;
        if (hasExtension(path, &.{ ".py", ".pyi" })) {
            const tabbed = try @import("python_indent.zig").normalize(allocator, output.items);
            output.deinit(allocator);
            return .{ .bytes = tabbed, .formatter = candidate.name };
        }
        return .{ .bytes = try output.toOwnedSlice(allocator), .formatter = candidate.name };
    }
    return if (saw_candidate) Error.FormatterFailed else Error.FormatterNotFound;
}

fn hasExtension(path: []const u8, extensions: []const []const u8) bool {
    const ext = std.fs.path.extension(path);
    for (extensions) |extension| if (std.ascii.eqlIgnoreCase(ext, extension)) return true;
    return false;
}

test "formatter selection recognizes C Python and Rust paths" {
    try std.testing.expect(hasExtension("main.c", &.{".c"}));
    for ([_][]const u8{ "main.cpp", "main.CPP", "module.cppm", "module.ixx", "main.C", "main.c++" }) |path| try std.testing.expect(hasExtension(path, &.{ ".c", ".cpp", ".cppm", ".ixx", ".c++" }));
    try std.testing.expect(hasExtension("script.py", &.{ ".py", ".pyi" }));
    try std.testing.expect(hasExtension("src/main.rs", &.{".rs"}));
    try std.testing.expect(!hasExtension("README.md", &.{ ".c", ".py", ".rs" }));
}

test "whole-file format cannot rewrite notebook cells or preservation capsule" {
    try std.testing.expectError(Error.UnsupportedLanguage, run(std.testing.allocator, std.testing.io, "cells.py", "# %%\nx = 1\n", null));
    try std.testing.expectError(Error.UnsupportedLanguage, run(std.testing.allocator, std.testing.io, "cells.ipynb", "# %% nitro-cell=0\nx = 1\n# nitro-notebook-v1: capsule\n", null));
}

test "C formatting keeps typed tabs and configured widths while inheriting project style" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const path = try std.fs.path.join(t.allocator, &.{ root, "main.cpp" });
    defer t.allocator.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".clang-format", .data = "BasedOnStyle: LLVM\nIndentWidth: 2\nUseTab: Never\nBreakBeforeBraces: Allman\nAllowShortFunctionsOnASingleLine: None\n" });
    for ([_]u8{ 2, 4, 8 }) |width| {
        var formatted = runWithTabWidth(t.allocator, t.io, path, "int main() {\n\treturn 0;\n}\n", null, width) catch |err| switch (err) {
            error.FormatterNotFound => return error.SkipZigTest,
            else => return err,
        };
        defer formatted.deinit(t.allocator);
        try t.expectEqualStrings("int main()\n{\n\treturn 0;\n}\n", formatted.bytes);
        var twice = try runWithTabWidth(t.allocator, t.io, path, formatted.bytes, null, width);
        defer twice.deinit(t.allocator);
        try t.expectEqualStrings(formatted.bytes, twice.bytes);
        // AccessModifierOffset remains project-owned (-2 for LLVM), so its
        // alignment exposes the actual configured width, beyond just UseTab.
        var member = try runWithTabWidth(t.allocator, t.io, path, "class Thing { public: int value; };\n", null, width);
        defer member.deinit(t.allocator);
        const expected = try std.fmt.allocPrint(t.allocator, "class Thing\n{{\n{s}public:\n\tint value;\n}};\n", .{("      ")[0 .. width - 2]});
        defer t.allocator.free(expected);
        try t.expectEqualStrings(expected, member.bytes);
    }
}
