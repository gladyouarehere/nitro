//! reverse/mirror — the open project as plain files an agent can read,
//! grep and edit, kept in step with the window.
//!
//! `<config>/nitro/re/mirror/<binary>-<hash>/` holds `functions.tsv`,
//! `callgraph.txt`, `view.txt` (what the human is looking at), `c/0x<addr>.c`
//! for every function decompiled this session, and `names.tsv`. Editing a
//! name in `names.tsv` renames that function live; the window rewrites the
//! file after any rename, so it always shows the current names. Writes go
//! through the coalescing metadata writer; the frame thread only formats.
const std = @import("std");
const model = @import("model.zig");
const projects = @import("projects.zig");
const callview = @import("callview.zig");

pub const max_names_bytes: usize = 16 * 1024 * 1024;

pub fn dirFor(allocator: std.mem.Allocator, binary: []const u8) ![]u8 {
    const root = try projects.configRoot(allocator);
    defer allocator.free(root);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(binary, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    const name = try std.fmt.allocPrint(allocator, "{s}-{s}", .{ std.fs.path.basename(binary), hex[0..12] });
    defer allocator.free(name);
    return std.fs.path.join(allocator, &.{ root, "mirror", name });
}

pub fn readme(allocator: std.mem.Allocator, project: *const model.Project) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\# {s} — live reverse-engineering mirror
        \\
        \\Binary: {s}
        \\
        \\Files here follow the open nitro window; every name is the current one.
        \\
        \\| File | Contents |
        \\|---|---|
        \\| `functions.tsv` | address, size, name, original name, callers, callees |
        \\| `names.tsv` | address and name of every function. **Edit a name and save: the window renames it live.** |
        \\| `callgraph.txt` | every function with what it calls and who calls it (after the first call-chain request) |
        \\| `view.txt` | what the human sees now: tab, function, C line, the call tree on screen |
        \\| `c/0x<address>.c` | Ghidra C of each function decompiled this session |
        \\
        \\Commands (JSON on stdout; see REVERSE_ENGINEERING.md):
        \\
        \\```sh
        \\nitro re view                               # the screen, as data
        \\nitro re callgraph NAME --up 10 --down 3     # call tree text + JSON
        \\nitro re decompile NAME                      # C with current names
        \\printf 'old new\n0x1149 parse\n' | nitro re rename-batch
        \\```
        \\
    , .{ project.display_name, project.binary_path });
}

pub fn functions(allocator: std.mem.Allocator, project: *const model.Project, graph: ?*const callview.Graph) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("address\tsize\tname\traw\tcallers\tcallees\n");
    for (project.app_symbols, 0..) |symbol, index| {
        try w.print("0x{x}\t{d}\t{s}\t{s}\t", .{ symbol.address, symbol.size, symbol.display_name, symbol.raw_name });
        if (graph) |g| {
            if (index < g.data.function_count) {
                const node: u32 = @intCast(index);
                try w.print("{d}\t{d}\n", .{ g.data.callers(node).len, g.data.callees(node).len });
                continue;
            }
        }
        try w.writeAll("\t\n");
    }
    return out.toOwnedSlice();
}

pub fn names(allocator: std.mem.Allocator, project: *const model.Project) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("# address<TAB>name — edit a name and save to rename it in the window\n");
    for (project.app_symbols) |symbol| try w.print("0x{x}\t{s}\n", .{ symbol.address, symbol.display_name });
    return out.toOwnedSlice();
}

pub const NameEdit = struct { address: u64, name: []const u8 };

/// Lines of `names.tsv` whose name differs from the function's current
/// one. Unknown addresses, comments and malformed lines are skipped.
pub fn changedNames(allocator: std.mem.Allocator, project: *const model.Project, bytes: []const u8) ![]NameEdit {
    var edits: std.ArrayList(NameEdit) = .empty;
    errdefer edits.deinit(allocator);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const address = model.parseHexAddress(std.mem.trim(u8, line[0..tab], " ")) orelse continue;
        const name = std.mem.trim(u8, line[tab + 1 ..], " \t");
        if (name.len == 0 or name.len > 512 or !std.unicode.utf8ValidateSlice(name)) continue;
        const target = project.targetByLocation(address, null) orelse continue;
        if (std.mem.eql(u8, target.display_name, name)) continue;
        try edits.append(allocator, .{ .address = address, .name = name });
    }
    return edits.toOwnedSlice(allocator);
}

pub fn callgraphText(allocator: std.mem.Allocator, project: *const model.Project, graph: *callview.Graph) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("# function address: calls → … | called by ← …\n");
    for (0..graph.data.function_count) |index| {
        const node: u32 = @intCast(index);
        const callees = graph.data.callees(node);
        const callers = graph.data.callers(node);
        try w.print("{s} 0x{x}:", .{ graph.label(project, node), project.app_symbols[index].address });
        if (callees.len != 0) {
            try w.writeAll(" calls →");
            for (callees, 0..) |callee, i| try w.print("{s} {s}", .{ if (i == 0) "" else ",", graph.label(project, callee) });
        }
        if (callers.len != 0) {
            try w.writeAll(" | called by ←");
            for (callers, 0..) |caller, i| try w.print("{s} {s}", .{ if (i == 0) "" else ",", graph.label(project, caller) });
        }
        try w.writeByte('\n');
    }
    return out.toOwnedSlice();
}

pub fn decompiled(allocator: std.mem.Allocator, project: *const model.Project, library: ?usize) ![]u8 {
    const code = try project.renderDecompilation(allocator, library);
    defer allocator.free(code);
    const name = project.displayForAddress(project.decompilation_address, library) orelse "?";
    return std.fmt.allocPrint(allocator, "// {s} @ 0x{x}{s}{s} — Ghidra C via r2ghidra, current names\n{s}\n", .{
        name,
        project.decompilation_address,
        if (library != null) " in " else "",
        project.libraryIdentity(library) orelse "",
        code,
    });
}

const testing = std.testing;

test "names.tsv round-trips and only reports real changes" {
    const allocator = testing.allocator;
    var project = try model.Project.init(allocator, "/tmp/mirror-test");
    defer project.deinit();
    const symbols = try allocator.alloc(model.Symbol, 2);
    symbols[0] = .{ .raw_name = try allocator.dupe(u8, "main"), .display_name = try allocator.dupe(u8, "main"), .address = 0x1149, .size = 16 };
    symbols[1] = .{ .raw_name = try allocator.dupe(u8, "sub_1200"), .display_name = try allocator.dupe(u8, "sub_1200"), .address = 0x1200, .size = 16 };
    project.adopt(symbols, &.{});

    const written = try names(allocator, &project);
    defer allocator.free(written);
    const unchanged = try changedNames(allocator, &project, written);
    defer allocator.free(unchanged);
    try testing.expectEqual(@as(usize, 0), unchanged.len);

    const edited = "# header\n0x1149\tmain\n0x1200\tparse_packet\r\n0x9999\tghost\nbroken line\n0x1149\t\n";
    const edits = try changedNames(allocator, &project, edited);
    defer allocator.free(edits);
    try testing.expectEqual(@as(usize, 1), edits.len);
    try testing.expectEqual(@as(u64, 0x1200), edits[0].address);
    try testing.expectEqualStrings("parse_packet", edits[0].name);
}
