//! End-to-end checks against the compiled C/C++ fixtures. These are real ELF
//! binaries with PIE/RELRO/NOW/NX, stack protector, fortify, stripped and
//! non-PIE variants; the assertions come from the same binutils an analyst
//! would use, not from the parser under test.
const std = @import("std");
const support = @import("test_support.zig");

fn require(name: []const u8) !struct { path: []u8, allocator: std.mem.Allocator } {
    const allocator = std.testing.allocator;
    return .{ .path = try support.requireFixture(allocator, name), .allocator = allocator };
}

fn run(io: std.Io, argv: []const []const u8) !support.ToolResult {
    return support.runTool(std.testing.allocator, io, argv, 64 * 1024 * 1024);
}

test "debug fixture really has PIE, RELRO/NOW, NX stack and fortified stack checks" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const fixture = try require("demo_debug");
    defer fixture.allocator.free(fixture.path);

    const header = try run(io, &.{ "readelf", "-h", fixture.path });
    defer header.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, header.stdout, "DYN (Position-Independent Executable file)") != null);

    const segments = try run(io, &.{ "readelf", "-lW", fixture.path });
    defer segments.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, segments.stdout, "GNU_RELRO") != null);
    const stack = std.mem.indexOf(u8, segments.stdout, "GNU_STACK") orelse return error.MissingGnuStack;
    const stack_line = segments.stdout[stack..std.mem.indexOfScalarPos(u8, segments.stdout, stack, '\n').?];
    try std.testing.expect(std.mem.indexOf(u8, stack_line, "RW") != null);
    try std.testing.expect(std.mem.indexOf(u8, stack_line, "RWE") == null);

    const dynamic = try run(io, &.{ "readelf", "-dW", fixture.path });
    defer dynamic.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, dynamic.stdout, "BIND_NOW") != null);
    try std.testing.expect(std.mem.indexOf(u8, dynamic.stdout, "NOW PIE") != null);

    const disassembly = try run(io, &.{ "objdump", "-d", "--no-show-raw-insn", fixture.path });
    defer disassembly.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, disassembly.stdout, "endbr64") != null);
    try std.testing.expect(std.mem.indexOf(u8, disassembly.stdout, "__stack_chk_fail") != null);
    try std.testing.expect(std.mem.indexOf(u8, disassembly.stdout, "__vsnprintf_chk") != null);
}

test "stripped fixtures have no .symtab but still disassemble real calls" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    for ([_][]const u8{ "demo_stripped", "demo_cpp_stripped" }) |name| {
        const fixture = try require(name);
        defer fixture.allocator.free(fixture.path);
        const sections = try run(io, &.{ "readelf", "-SW", fixture.path });
        defer sections.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.indexOf(u8, sections.stdout, ".symtab") == null);
        const nm = try run(io, &.{ "nm", "-S", "--defined-only", fixture.path });
        defer nm.deinit(std.testing.allocator);
        try std.testing.expect(!nm.success or nm.stdout.len == 0);
        const disassembly = try run(io, &.{ "objdump", "-d", "-C", "--no-show-raw-insn", fixture.path });
        defer disassembly.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.indexOf(u8, disassembly.stdout, "call") != null);
    }
}

test "non-PIE fixture keeps absolute addresses without a static symbol table" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const fixture = try require("demo_nopie");
    defer fixture.allocator.free(fixture.path);
    const header = try run(io, &.{ "readelf", "-h", fixture.path });
    defer header.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, header.stdout, "EXEC (Executable file)") != null);
    const sections = try run(io, &.{ "readelf", "-SW", fixture.path });
    defer sections.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, sections.stdout, ".symtab") == null);
    const disassembly = try run(io, &.{ "objdump", "-d", "--no-show-raw-insn", fixture.path });
    defer disassembly.deinit(std.testing.allocator);
    const first = std.mem.indexOf(u8, disassembly.stdout, " <") orelse return error.NoInstructions;
    var address_start = first;
    while (address_start > 0 and !std.ascii.isWhitespace(disassembly.stdout[address_start - 1])) : (address_start -= 1) {}
    const address_text = disassembly.stdout[address_start..first];
    const address = std.fmt.parseInt(u64, std.mem.trim(u8, address_text, " \t"), 16) catch 0;
    try std.testing.expect(address >= 0x100000);
}

test "shared and linked fixtures expose only the intended dynamic exports" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const shared = try require("libfixture_stripped.so");
    defer shared.allocator.free(shared.path);
    const nm = try run(io, &.{ "nm", "-D", "-S", "-n", "-C", "--defined-only", shared.path });
    defer nm.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, nm.stdout, "lib_add") != null);
    try std.testing.expect(std.mem.indexOf(u8, nm.stdout, "lib_transform") != null);
    try std.testing.expect(std.mem.indexOf(u8, nm.stdout, "lib_internal") == null);

    const linked = try require("demo_linked");
    defer linked.allocator.free(linked.path);
    const needed = try run(io, &.{ "readelf", "-dW", linked.path });
    defer needed.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, needed.stdout, "Shared library: [libfixture.so]") != null);
    try std.testing.expect(std.mem.indexOf(u8, needed.stdout, "Shared library: [libc.so.6]") != null);
}
