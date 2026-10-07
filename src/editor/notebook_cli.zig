//! Headless notebook conversion; no kernel or optional Python dependency.
//! Exports are atomic and never replace an existing destination.
const std = @import("std");
const notebook = @import("notebook.zig");

pub fn exportFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, bytes: []const u8) !void {
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const temp = try std.fmt.allocPrint(allocator, "{s}.nitro-export-{s}", .{ path, std.fmt.bytesToHex(nonce, .lower) });
    defer allocator.free(temp);
    const cwd = std.Io.Dir.cwd();
    var file = try cwd.createFile(io, temp, .{ .exclusive = true });
    var open = true;
    defer if (open) file.close(io);
    defer cwd.deleteFile(io, temp) catch {};
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    file.close(io);
    open = false;
    try cwd.renamePreserve(temp, cwd, path, io);
}

pub fn convert(allocator: std.mem.Allocator, io: std.Io, input: []const u8, output: []const u8) !void {
    const from_notebook = notebook.isNotebook(input);
    const to_notebook = notebook.isNotebook(output);
    const input_python = std.ascii.eqlIgnoreCase(std.fs.path.extension(input), ".py");
    const output_python = std.ascii.eqlIgnoreCase(std.fs.path.extension(output), ".py");
    if (!((from_notebook and output_python) or (input_python and to_notebook)))
        return error.ExpectedNotebookAndPythonPaths;
    // A self-contained Python projection includes base64 preservation data and
    // can exceed its raw notebook's size. Accept the same 64 MiB projection
    // bound as notebook loading instead of rejecting our own exports.
    const source = try std.Io.Dir.cwd().readFileAlloc(io, input, allocator, .limited(if (from_notebook) 16 * 1024 * 1024 else 64 * 1024 * 1024));
    defer allocator.free(source);
    const converted = if (from_notebook)
        try notebook.toPython(allocator, source)
    else
        try notebook.toNotebook(allocator, source);
    defer allocator.free(converted);
    try exportFile(allocator, io, output, converted);
    std.debug.print("converted {s} -> {s}\n", .{ input, output });
}

test "conversion refuses existing destination without changing either file" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "source.py", .data = "# %%\nx = 1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "target.ipynb", .data = "keep existing" });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const source = try std.fs.path.join(a, &.{ root_buf[0..root_len], "source.py" });
    defer a.free(source);
    const target = try std.fs.path.join(a, &.{ root_buf[0..root_len], "target.ipynb" });
    defer a.free(target);
    try std.testing.expectError(error.PathAlreadyExists, convert(a, io, source, target));
    const kept = try tmp.dir.readFileAlloc(io, "target.ipynb", a, .limited(1024));
    defer a.free(kept);
    try std.testing.expectEqualStrings("keep existing", kept);
    const original = try tmp.dir.readFileAlloc(io, "source.py", a, .limited(1024));
    defer a.free(original);
    try std.testing.expectEqualStrings("# %%\nx = 1\n", original);
}

test "large notebook exports remain importable when preservation pushes Python beyond 16 MiB" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = try a.alloc(u8, 8 * 1024 * 1024);
    defer a.free(content);
    @memset(content, 'x');
    const json = try std.fmt.allocPrint(
        a,
        "{{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{{}},\"cells\":[{{\"cell_type\":\"code\",\"id\":\"large\",\"metadata\":{{}},\"source\":\"# {s}\\n\",\"execution_count\":null,\"outputs\":[]}}]}}",
        .{content},
    );
    defer a.free(json);
    try tmp.dir.writeFile(io, .{ .sub_path = "large.ipynb", .data = json });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const input = try std.fs.path.join(a, &.{ root_buf[0..root_len], "large.ipynb" });
    defer a.free(input);
    const python = try std.fs.path.join(a, &.{ root_buf[0..root_len], "large.py" });
    defer a.free(python);
    const output = try std.fs.path.join(a, &.{ root_buf[0..root_len], "restored.ipynb" });
    defer a.free(output);
    try convert(a, io, input, python);
    const exported = try tmp.dir.readFileAlloc(io, "large.py", a, .limited(64 * 1024 * 1024));
    defer a.free(exported);
    try std.testing.expect(exported.len > 16 * 1024 * 1024);
    try convert(a, io, python, output);
    const restored = try tmp.dir.readFileAlloc(io, "restored.ipynb", a, .limited(16 * 1024 * 1024));
    defer a.free(restored);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, restored, .{});
    defer parsed.deinit();
    const cell = parsed.value.object.get("cells").?.array.items[0];
    const source = cell.object.get("source").?.string;
    try std.testing.expectEqualStrings("large", cell.object.get("id").?.string);
    try std.testing.expectEqual(content.len + 3, source.len);
    try std.testing.expectEqualStrings("# ", source[0..2]);
    try std.testing.expectEqualStrings(content, source[2 .. source.len - 1]);
    try std.testing.expectEqual(@as(u8, '\n'), source[source.len - 1]);
}
