//! Self-contained Python percent-cell projection of nbformat v4 notebooks.
//! Conversion is worker-side. All returned byte slices and the Cell array are
//! owned by the caller; Cell.id and offsets borrow the input Python bytes.
//! A single hidden footer preserves the complete original JSON value. Stable
//! marker keys bind edited/reordered cells to it, never their current positions.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const footer_prefix = "# nitro-notebook-v1: ";
const footer_family = "# nitro-notebook-";
const literal_prefix = "# nitro-literal: ";
const identity_prefix = "nitro-cell=";

pub const Kind = enum { code, markdown, raw };
pub const Cell = struct {
    kind: Kind,
    marker_start: usize,
    source_start: usize,
    source_end: usize,
    /// Projection identity, not the notebook's optional nbformat id.
    id: []const u8 = "",
};

pub fn isNotebook(path: ?[]const u8) bool {
    return if (path) |p| std.ascii.endsWithIgnoreCase(p, ".ipynb") else false;
}

pub const Lex = struct {
    quote: u8 = 0,
    triple: bool = false,
    bracket_depth: usize = 0,
    continued: bool = false,
    pub fn scan(self: *Lex, line: []const u8) void {
        self.continued = false;
        var i: usize = 0;
        while (i < line.len) {
            const c = line[i];
            if (self.quote != 0) {
                if (c == '\\') {
                    i += @min(@as(usize, 2), line.len - i);
                    continue;
                }
                if (c == self.quote) {
                    if (!self.triple) {
                        self.quote = 0;
                    } else if (i + 2 < line.len and line[i + 1] == c and line[i + 2] == c) {
                        self.quote = 0;
                        self.triple = false;
                        i += 2;
                    }
                }
            } else {
                if (c == '#') return;
                switch (c) {
                    '(', '[', '{' => self.bracket_depth += 1,
                    ')', ']', '}' => self.bracket_depth -|= 1,
                    '\\' => if (i + 1 == line.len) {
                        self.continued = true;
                    },
                    else => {},
                }
                if (c == '\'' or c == '"') {
                    self.quote = c;
                    self.triple = i + 2 < line.len and line[i + 1] == c and line[i + 2] == c;
                    if (self.triple) i += 2;
                }
            }
            i += 1;
        }
        // Unclosed single-line strings cannot hide the next cell marker. A
        // backslash continuation, however, can legitimately cross a newline.
        if (!self.triple and (line.len == 0 or line[line.len - 1] != '\\')) self.quote = 0;
    }
};

pub const Marker = struct { kind: Kind, id: []const u8 };
pub fn marker(line: []const u8) ?Marker {
    if (!std.mem.startsWith(u8, line, "# %%")) return null;
    var tail = line[4..];
    if (tail.len > 0 and tail[0] != ' ' and tail[0] != '\t' and tail[0] != '\r') return null;
    tail = std.mem.trim(u8, tail, " \t\r");
    var kind: Kind = .code;
    if (std.mem.startsWith(u8, tail, "[markdown]")) {
        kind = .markdown;
        tail = tail[10..];
    } else if (std.mem.startsWith(u8, tail, "[raw]")) {
        kind = .raw;
        tail = tail[5..];
    } else if (std.mem.startsWith(u8, tail, "[code]")) {
        tail = tail[6..];
    }
    var words = std.mem.tokenizeAny(u8, tail, " \t\r");
    while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, identity_prefix)) return .{ .kind = kind, .id = word[identity_prefix.len..] };
    }
    return .{ .kind = kind, .id = "" };
}

/// Exported identity families are chosen not to occur anywhere in code source.
/// Tooling can recover actual boundaries in unfinished strings without mistaking
/// tutorial text inside valid strings for cell metadata.
pub fn markerNamespace(line: []const u8) ?[]const u8 {
    const m = marker(line) orelse return null;
    return identityNamespace(m.id);
}

fn identityNamespace(id: []const u8) ?[]const u8 {
    const dash = std.mem.indexOfScalar(u8, id, '-') orelse return null;
    return id[0 .. dash + 1];
}

fn lineEnd(text: []const u8, start: usize) usize {
    return if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |n| n else text.len;
}

/// Offset at which the preservation footer begins; useful for hiding it from
/// document presentation. This does not validate its JSON; conversion does.
pub fn capsuleStart(python: []const u8) ?usize {
    var lex: Lex = .{};
    var kind: Kind = .code;
    var saw_marker = false;
    var owned = false;
    var owned_namespace: ?[]const u8 = null;
    var pos: usize = 0;
    while (pos < python.len) {
        const end = lineEnd(python, pos);
        const line = python[pos..end];
        if (std.mem.startsWith(u8, line, footer_family)) {
            if (lex.quote == 0) return pos;
            // The first newly inserted cell can have a marker but no identity yet.
            if ((end == python.len or end + 1 == python.len) and
                (owned or (saw_marker and std.mem.startsWith(u8, line, footer_prefix)))) return pos;
        }
        if (lex.quote == 0 or owned) {
            if (marker(line)) |m| {
                const namespace = identityNamespace(m.id);
                const owned_marker = if (namespace) |n| if (owned_namespace) |owned_prefix| std.mem.eql(u8, n, owned_prefix) else false else false;
                if (lex.quote != 0 and !owned_marker) {
                    lex.scan(line);
                    pos = if (end < python.len) end + 1 else end;
                    continue;
                }
                if (m.id.len > 0) {
                    owned = true;
                    if (owned_namespace == null) owned_namespace = namespace;
                }
                saw_marker = true;
                kind = m.kind;
                lex = .{};
                pos = if (end < python.len) end + 1 else end;
                continue;
            }
        }
        if (kind == .code) lex.scan(line);
        pos = if (end < python.len) end + 1 else end;
    }
    return null;
}

pub fn parseCells(allocator: Allocator, python: []const u8) ![]Cell {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const capsule = try readCapsule(arena.allocator(), python);
    return parseCellsWithCapsule(allocator, python, capsule);
}

fn parseCellsWithCapsule(allocator: Allocator, python: []const u8, capsule: ?Capsule) ![]Cell {
    const visible_end = if (capsule) |c| c.start else python.len;
    var list: std.ArrayList(Cell) = .empty;
    errdefer list.deinit(allocator);
    var current: ?Cell = null;
    var lex: Lex = .{};
    var pos: usize = 0;
    while (pos < visible_end) {
        const end = lineEnd(python[0..visible_end], pos);
        const line = python[pos..end];
        const candidate = marker(line);
        const owned_boundary = if (candidate) |m| if (capsule) |c| m.id.len > 0 and keyIndex(c.keys, m.id) != null else false else false;
        if (lex.quote == 0 or owned_boundary) {
            if (candidate) |m| {
                if (current) |c| {
                    var finished = c;
                    finished.source_end = sourceEnd(python, c, pos);
                    try list.append(allocator, finished);
                } else if (pos > 0) {
                    try list.append(allocator, .{ .kind = .code, .marker_start = 0, .source_start = 0, .source_end = pos });
                }
                current = .{ .kind = m.kind, .marker_start = pos, .source_start = if (end < visible_end) end + 1 else end, .source_end = visible_end, .id = m.id };
                lex = .{};
                pos = if (end < visible_end) end + 1 else end;
                continue;
            }
        }
        if (current == null or current.?.kind == .code) lex.scan(line);
        pos = if (end < visible_end) end + 1 else end;
    }
    if (current) |c| {
        var finished = c;
        finished.source_end = sourceEnd(python, c, visible_end);
        try list.append(allocator, finished);
    } else if (visible_end > 0 or capsule == null) {
        try list.append(allocator, .{ .kind = .code, .marker_start = 0, .source_start = 0, .source_end = visible_end });
    }
    for (list.items, 0..) |cell, i| {
        if (cell.id.len == 0) continue;
        const c = capsule orelse return error.MissingNotebookCapsule;
        if (keyIndex(c.keys, cell.id) == null) return error.InvalidCellIdentity;
        for (list.items[0..i]) |other| {
            if (std.mem.eql(u8, other.id, cell.id)) return error.DuplicateCellIdentity;
        }
    }
    return list.toOwnedSlice(allocator);
}

fn sourceEnd(python: []const u8, cell: Cell, boundary: usize) usize {
    // Owned exports always append one structural newline after each source.
    if (cell.id.len > 0 and boundary > cell.source_start and python[boundary - 1] == '\n') return boundary - 1;
    return boundary;
}

pub fn freeCells(allocator: Allocator, cells: []Cell) void {
    allocator.free(cells);
}

pub fn cellAt(cells: []const Cell, offset: usize) ?usize {
    for (cells, 0..) |cell, i| {
        const boundary = if (i + 1 < cells.len) cells[i + 1].marker_start else cell.source_end + 1;
        if (offset >= cell.marker_start and offset < boundary) return i;
    }
    return null;
}

/// Decode an editable cell to exact execution/notebook source bytes.
pub fn cellSource(allocator: Allocator, python: []const u8, cell: Cell) ![]u8 {
    if (cell.source_start > cell.source_end or cell.source_end > python.len) return error.InvalidCellRange;
    const text = python[cell.source_start..cell.source_end];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var pos: usize = 0;
    var lex: Lex = .{};
    while (pos < text.len) {
        const end = lineEnd(text, pos);
        var line = text[pos..end];
        if (cell.kind != .code) {
            if (std.mem.startsWith(u8, line, "# ")) {
                line = line[2..];
            } else if (std.mem.eql(u8, line, "#")) {
                line = "";
            }
        } else if (cell.id.len > 0 and lex.quote == 0 and std.mem.startsWith(u8, line, literal_prefix)) {
            line = line[literal_prefix.len..];
        }
        try out.appendSlice(allocator, line);
        if (end < text.len) try out.append(allocator, '\n');
        if (cell.kind == .code) lex.scan(line);
        pos = if (end < text.len) end + 1 else end;
    }
    return out.toOwnedSlice(allocator);
}

fn parseJson(allocator: Allocator, bytes: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, allocator, bytes, .{ .max_value_len = std.math.maxInt(u32), .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidNotebookJson,
    };
}

fn int(value: Value) ?i64 {
    return switch (value) {
        .integer => |n| n,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn field(value: Value, key: []const u8) !Value {
    if (value != .object) return error.InvalidNotebook;
    return value.object.get(key) orelse error.InvalidNotebook;
}

fn validateNotebook(root: Value) !void {
    if ((int(try field(root, "nbformat")) orelse return error.InvalidNotebook) != 4) return error.UnsupportedNotebookFormat;
    const minor = int(try field(root, "nbformat_minor")) orelse return error.InvalidNotebook;
    if (minor < 0 or minor > 5) return error.UnsupportedNotebookFormat;
    const metadata = try field(root, "metadata");
    if (metadata != .object) return error.InvalidNotebook;
    var explicit_python = false;
    if (metadata.object.get("language_info")) |info| {
        if (info != .object) return error.InvalidNotebook;
        if (info.object.get("name")) |name| {
            if (name != .string) return error.InvalidNotebook;
            if (!std.ascii.eqlIgnoreCase(name.string, "python")) return error.NonPythonNotebook;
            explicit_python = true;
        }
    }
    if (metadata.object.get("kernelspec")) |spec| {
        if (spec != .object) return error.InvalidNotebook;
        if (spec.object.get("language")) |language| {
            if (language != .string) return error.InvalidNotebook;
            if (!std.ascii.eqlIgnoreCase(language.string, "python")) return error.NonPythonNotebook;
        } else if (spec.object.get("name")) |name| {
            if (name != .string) return error.InvalidNotebook;
            if (!explicit_python and !std.ascii.startsWithIgnoreCase(name.string, "python")) return error.NonPythonNotebook;
        }
    }
    const cells = try field(root, "cells");
    if (cells != .array) return error.InvalidNotebook;
    for (cells.array.items) |cell| {
        _ = try notebookKind(cell);
        if (try field(cell, "metadata") != .object) return error.InvalidNotebook;
        const source = try field(cell, "source");
        switch (source) {
            .string => {},
            .array => |a| for (a.items) |part| {
                if (part != .string) return error.InvalidNotebook;
            },
            else => return error.InvalidNotebook,
        }
        if (cell.object.get("id")) |id| {
            if (id != .string) return error.InvalidNotebook;
        }
        if (try notebookKind(cell) == .code) {
            if (try field(cell, "outputs") != .array) return error.InvalidNotebook;
            const count = try field(cell, "execution_count");
            if (count != .null and (int(count) == null or int(count).? < 0)) return error.InvalidNotebook;
        }
    }
}

fn notebookKind(cell: Value) !Kind {
    const kind = try field(cell, "cell_type");
    if (kind != .string) return error.InvalidNotebook;
    if (std.mem.eql(u8, kind.string, "code")) return .code;
    if (std.mem.eql(u8, kind.string, "markdown")) return .markdown;
    if (std.mem.eql(u8, kind.string, "raw")) return .raw;
    return error.UnsupportedCellType;
}

fn notebookSource(allocator: Allocator, cell: Value) ![]const u8 {
    const source = try field(cell, "source");
    if (source == .string) return source.string;
    var out: std.ArrayList(u8) = .empty;
    for (source.array.items) |part| try out.appendSlice(allocator, part.string);
    return out.toOwnedSlice(allocator);
}

const Capsule = struct { start: usize, notebook: Value, keys: []Value };
fn readCapsule(allocator: Allocator, python: []const u8) !?Capsule {
    const start = capsuleStart(python) orelse return null;
    const end = lineEnd(python, start);
    const line = python[start..end];
    if (!std.mem.startsWith(u8, line, footer_prefix)) return error.UnsupportedNotebookCapsule;
    if (end < python.len and end + 1 != python.len) return error.InvalidNotebookCapsule;
    const encoded = line[footer_prefix.len..];
    const decoder = std.base64.standard.Decoder;
    const len = decoder.calcSizeForSlice(encoded) catch return error.InvalidNotebookCapsule;
    const bytes = try allocator.alloc(u8, len);
    decoder.decode(bytes, encoded) catch return error.InvalidNotebookCapsule;
    const envelope = parseJson(allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidNotebookCapsule,
    };
    if (envelope != .object) return error.InvalidNotebookCapsule;
    const version = envelope.object.get("version") orelse return error.InvalidNotebookCapsule;
    if ((int(version) orelse return error.InvalidNotebookCapsule) != 1) return error.UnsupportedNotebookCapsule;
    const notebook = envelope.object.get("notebook") orelse return error.InvalidNotebookCapsule;
    try validateNotebook(notebook);
    const keys = envelope.object.get("keys") orelse return error.InvalidNotebookCapsule;
    if (keys != .array or keys.array.items.len != (try field(notebook, "cells")).array.items.len) return error.InvalidNotebookCapsule;
    for (keys.array.items, 0..) |key, i| {
        if (key != .string or key.string.len == 0) return error.InvalidNotebookCapsule;
        for (key.string) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidNotebookCapsule;
        }
        for (keys.array.items[0..i]) |other| {
            if (std.mem.eql(u8, other.string, key.string)) return error.InvalidNotebookCapsule;
        }
    }
    return .{ .start = start, .notebook = notebook, .keys = keys.array.items };
}

fn keyIndex(keys: []const Value, key: []const u8) ?usize {
    for (keys, 0..) |k, i| if (std.mem.eql(u8, k.string, key)) return i;
    return null;
}

fn appendCapsule(allocator: Allocator, out: *std.ArrayList(u8), notebook: Value, keys: []const Value) !void {
    const bytes = try std.json.Stringify.valueAlloc(allocator, .{ .version = 1, .notebook = notebook, .keys = keys }, .{});
    defer allocator.free(bytes);
    const encoder = std.base64.standard.Encoder;
    const encoded = try allocator.alloc(u8, encoder.calcSize(bytes.len));
    defer allocator.free(encoded);
    _ = encoder.encode(encoded, bytes);
    try out.appendSlice(allocator, footer_prefix);
    try out.appendSlice(allocator, encoded);
    try out.append(allocator, '\n');
}

pub fn toPython(allocator: Allocator, json: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try parseJson(a, json);
    try validateNotebook(root);
    return exportNotebook(allocator, a, root);
}

fn exportNotebook(allocator: Allocator, a: Allocator, root: Value) ![]u8 {
    const cells = (try field(root, "cells")).array.items;
    const keys = try a.alloc(Value, cells.len);
    const prepared = try a.alloc(struct { source: []const u8, kind: Kind }, cells.len);
    var reserved_namespaces = std.StringHashMap(void).init(a);
    defer reserved_namespaces.deinit();
    for (cells, prepared) |cell, *item| {
        item.* = .{ .source = try notebookSource(a, cell), .kind = try notebookKind(cell) };
        if (item.kind != .code) continue;
        var pos: usize = 0;
        while (pos < item.source.len) {
            const end = lineEnd(item.source, pos);
            if (markerNamespace(item.source[pos..end])) |reserved| {
                try reserved_namespaces.put(reserved, {});
            }
            pos = if (end < item.source.len) end + 1 else end;
        }
    }
    var namespace_buf: [32]u8 = undefined;
    var namespace: []const u8 = undefined;
    var candidate: usize = 0;
    while (true) : (candidate += 1) {
        namespace = try std.fmt.bufPrint(&namespace_buf, "n{d}-", .{candidate});
        if (!reserved_namespaces.contains(namespace)) break;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (prepared, 0..) |item, i| {
        const key = try std.fmt.allocPrint(a, "{s}{d}", .{ namespace, i });
        keys[i] = .{ .string = key };
        const kind = item.kind;
        try out.appendSlice(allocator, "# %%");
        if (kind != .code) {
            try out.appendSlice(allocator, if (kind == .markdown) " [markdown]" else " [raw]");
        }
        try out.appendSlice(allocator, " nitro-cell=");
        try out.appendSlice(allocator, key);
        try out.append(allocator, '\n');
        const source = item.source;
        var lex: Lex = .{};
        var pos: usize = 0;
        while (pos < source.len) {
            const end = lineEnd(source, pos);
            const line = source[pos..end];
            if (kind != .code) {
                try out.appendSlice(allocator, "# ");
            } else if (lex.quote == 0 and (std.mem.startsWith(u8, line, footer_family) or std.mem.startsWith(u8, line, literal_prefix) or marker(line) != null)) {
                try out.appendSlice(allocator, literal_prefix);
            }
            try out.appendSlice(allocator, line);
            if (end < source.len) try out.append(allocator, '\n');
            if (kind == .code) lex.scan(line);
            pos = if (end < source.len) end + 1 else end;
        }
        try out.append(allocator, '\n');
    }
    try appendCapsule(allocator, &out, root, keys);
    return out.toOwnedSlice(allocator);
}

fn emptyNotebook(allocator: Allocator) !Value {
    return parseJson(allocator, "{\"cells\":[],\"metadata\":{\"kernelspec\":{\"display_name\":\"Python 3\",\"language\":\"python\",\"name\":\"python3\"},\"language_info\":{\"name\":\"python\"}},\"nbformat\":4,\"nbformat_minor\":5}");
}

fn emptyCell(allocator: Allocator, kind: Kind) !Value {
    var cell: Value = .{ .object = .empty };
    try cell.object.put(allocator, "cell_type", .{ .string = @tagName(kind) });
    try cell.object.put(allocator, "metadata", .{ .object = .empty });
    return cell;
}

fn resetOutputs(allocator: Allocator, cell: *Value) !void {
    try cell.object.put(allocator, "outputs", .{ .array = std.array_list.Managed(Value).init(allocator) });
    try cell.object.put(allocator, "execution_count", .null);
    if (cell.object.get("metadata")) |metadata| if (metadata == .object) {
        if (metadata.object.getPtr(experiment_key)) |exp| if (exp.* == .object) {
            _ = exp.object.swapRemove("upstream");
            _ = exp.object.swapRemove("duration_ms");
        };
    };
}

fn convert(allocator: Allocator, python: []const u8, cells: []const Cell, capsule: ?Capsule) !Value {
    var root = if (capsule) |c| c.notebook else try emptyNotebook(allocator);
    var result = std.array_list.Managed(Value).init(allocator);
    for (cells, 0..) |cell, index| {
        const source = try cellSource(allocator, python, cell);
        var value: Value = undefined;
        var unchanged = false;
        var original_kind: ?Kind = null;
        if (capsule != null and cell.id.len > 0) {
            const c = capsule.?;
            const original = (try field(c.notebook, "cells")).array.items[keyIndex(c.keys, cell.id) orelse return error.InvalidCellIdentity];
            value = original;
            original_kind = try notebookKind(original);
            unchanged = cell.kind == original_kind.? and std.mem.eql(u8, source, try notebookSource(allocator, original));
        } else {
            value = try emptyCell(allocator, cell.kind);
            // Include the cell position and a collision suffix; notebook ids do
            // not change merely because existing projection cells are reordered.
            var suffix: usize = 0;
            while (true) : (suffix += 1) {
                const candidate = try std.fmt.allocPrint(allocator, "nitro-new-{d}-{d}", .{ index, suffix });
                var collision = false;
                if (capsule) |c| {
                    for ((try field(c.notebook, "cells")).array.items) |old| {
                        if (old.object.get("id")) |id| {
                            if (std.mem.eql(u8, id.string, candidate)) collision = true;
                        }
                    }
                }
                if (!collision) {
                    try value.object.put(allocator, "id", .{ .string = candidate });
                    break;
                }
            }
        }
        try value.object.put(allocator, "cell_type", .{ .string = @tagName(cell.kind) });
        if (!unchanged) try value.object.put(allocator, "source", .{ .string = source });
        if (cell.kind == .code) {
            if (original_kind != null and original_kind.? != .code) _ = value.object.swapRemove("attachments");
            if (!unchanged) try resetOutputs(allocator, &value);
        } else if (original_kind == .code) {
            _ = value.object.swapRemove("outputs");
            _ = value.object.swapRemove("execution_count");
        }
        try result.append(value);
    }
    try root.object.put(allocator, "cells", .{ .array = result });
    return root;
}

pub fn toNotebook(allocator: Allocator, python: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const capsule = try readCapsule(a, python);
    const cells = try parseCellsWithCapsule(a, python, capsule);
    const root = try convert(a, python, cells, capsule);
    return std.json.Stringify.valueAlloc(allocator, root, .{ .whitespace = .indent_2 });
}

fn updatedPython(allocator: Allocator, python: []const u8, cells: []const Cell, root: Value, capsule: ?Capsule) ![]u8 {
    if (capsule) |c| {
        var all_owned = true;
        for (cells) |cell| {
            if (cell.id.len == 0) all_owned = false;
        }
        if (all_owned) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, python[0..c.start]);
            const keys = try allocator.alloc(Value, cells.len);
            defer allocator.free(keys);
            for (cells, 0..) |cell, i| keys[i] = .{ .string = cell.id };
            try appendCapsule(allocator, &out, root, keys);
            return out.toOwnedSlice(allocator);
        }
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return exportNotebook(allocator, arena.allocator(), root);
}

pub fn applyOutputs(allocator: Allocator, python: []const u8, cell_index: usize, outputs_json: []const u8, execution_count: ?i64) ![]u8 {
    return applyOutputsImpl(allocator, python, cell_index, outputs_json, execution_count, null);
}
pub fn applyRecordedOutputs(allocator: Allocator, python: []const u8, cell_index: usize, outputs_json: []const u8, execution_count: ?i64, duration_ms: u64) ![]u8 {
    return applyOutputsImpl(allocator, python, cell_index, outputs_json, execution_count, duration_ms);
}
fn applyOutputsImpl(allocator: Allocator, python: []const u8, cell_index: usize, outputs_json: []const u8, execution_count: ?i64, duration_ms: ?u64) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const capsule = try readCapsule(a, python);
    const cells = try parseCellsWithCapsule(a, python, capsule);
    if (cell_index >= cells.len or cells[cell_index].kind != .code) return error.InvalidExecutionCell;
    if (execution_count != null and execution_count.? < 0) return error.InvalidExecutionCount;
    const outputs = try parseJson(a, outputs_json);
    if (outputs != .array) return error.InvalidNotebookOutputs;
    for (outputs.array.items) |output| {
        if (output != .object) return error.InvalidNotebookOutputs;
        const output_type = output.object.get("output_type") orelse return error.InvalidNotebookOutputs;
        if (output_type != .string) return error.InvalidNotebookOutputs;
    }
    const root = try convert(a, python, cells, capsule);
    const cell = &(try field(root, "cells")).array.items[cell_index];
    try cell.object.put(a, "outputs", outputs);
    try cell.object.put(a, "execution_count", if (execution_count) |count| .{ .integer = count } else .null);
    if (duration_ms) |duration| {
        // A foreign value in our metadata slot must not discard an otherwise
        // valid execution result or overwrite the notebook's existing data.
        const exp: ?*Value = experiment(a, cell) catch |err| switch (err) {
            error.ExperimentMetadataConflict => null,
            else => return err,
        };
        if (exp) |record| {
            const values = (try field(root, "cells")).array.items;
            try record.object.put(a, "upstream", .{ .string = try std.fmt.allocPrint(a, "{x:0>16}", .{prefixHash(values, cell_index)}) });
            try record.object.put(a, "duration_ms", .{ .integer = @intCast(@min(duration, std.math.maxInt(i64))) });
        }
    }
    return updatedPython(allocator, python, cells, root, capsule);
}

/// Hash only earlier code sources, with explicit boundaries. This reports
/// upstream source drift, not a claim about arbitrary Python dependencies.
pub fn prefixHash(values: []const Value, index: usize) u64 {
    var hash = std.hash.Wyhash.init(0x4558504552494d);
    for (values[0..@min(index, values.len)]) |cell| {
        const kind = if (cell == .object) cell.object.get("cell_type") orelse .null else .null;
        if (kind != .string or !std.mem.eql(u8, kind.string, "code")) continue;
        const source = cell.object.get("source") orelse .null;
        var length: u64 = 0;
        if (source == .string) length = source.string.len else if (source == .array) for (source.array.items) |part| {
            if (part == .string) length +%= part.string.len;
        };
        // Explicit little-endian length keeps this fingerprint portable.
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, length, .little);
        hash.update(&bytes);
        if (source == .string) hash.update(source.string) else if (source == .array) for (source.array.items) |part| {
            if (part == .string) hash.update(part.string);
        };
    }
    return hash.final();
}
pub const experiment_key = "nitro.experiment.v1";
fn experiment(a: Allocator, cell: *Value) !*Value {
    const metadata = &cell.object.getPtr("metadata").?.*;
    if (metadata.object.getPtr(experiment_key) == null) try metadata.object.put(a, experiment_key, .{ .object = .empty });
    const exp = metadata.object.getPtr(experiment_key).?;
    if (exp.* != .object) return error.ExperimentMetadataConflict;
    return exp;
}
pub fn stampExecution(allocator: Allocator, python: []const u8, index: usize, duration_ms: u64) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const capsule = try readCapsule(a, python);
    const cells = try parseCellsWithCapsule(a, python, capsule);
    const root = try convert(a, python, cells, capsule);
    const values = (try field(root, "cells")).array.items;
    if (index >= values.len or cells[index].kind != .code) return error.InvalidExecutionCell;
    const exp = try experiment(a, &values[index]);
    try exp.object.put(a, "upstream", .{ .string = try std.fmt.allocPrint(a, "{x:0>16}", .{prefixHash(values, index)}) });
    try exp.object.put(a, "duration_ms", .{ .integer = @intCast(@min(duration_ms, std.math.maxInt(i64))) });
    return updatedPython(allocator, python, cells, root, capsule);
}
/// Pin/clear a persistent baseline without executing or changing cell source.
pub fn baseline(allocator: Allocator, python: []const u8, index: usize, pin: bool) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const capsule = try readCapsule(a, python);
    const cells = try parseCellsWithCapsule(a, python, capsule);
    const root = try convert(a, python, cells, capsule);
    const values = (try field(root, "cells")).array.items;
    if (index >= values.len or cells[index].kind != .code) return error.InvalidExecutionCell;
    const cell = &values[index];
    const exp = try experiment(a, cell);
    if (pin) {
        const outputs = cell.object.get("outputs") orelse return error.NoBaselineOutputs;
        if (outputs != .array or outputs.array.items.len == 0) return error.NoBaselineOutputs;
        var snapshot: Value = .{ .object = .empty };
        try snapshot.object.put(a, "source", cell.object.get("source").?);
        try snapshot.object.put(a, "outputs", outputs);
        try snapshot.object.put(a, "execution_count", cell.object.get("execution_count") orelse .null);
        try snapshot.object.put(a, "upstream", exp.object.get("upstream") orelse .null);
        try snapshot.object.put(a, "duration_ms", exp.object.get("duration_ms") orelse .null);
        try exp.object.put(a, "baseline", snapshot);
    } else _ = exp.object.swapRemove("baseline");
    return updatedPython(allocator, python, cells, root, capsule);
}

/// Restore just the pinned source, retaining the baseline and clearing current
/// execution data. This never claims that kernel memory was rolled back.
pub fn restoreBaseline(allocator: Allocator, python: []const u8, index: usize) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const capsule = try readCapsule(a, python);
    const cells = try parseCellsWithCapsule(a, python, capsule);
    const root = try convert(a, python, cells, capsule);
    const values = (try field(root, "cells")).array.items;
    if (index >= values.len or cells[index].kind != .code) return error.InvalidExecutionCell;
    const exp = try experiment(a, &values[index]);
    const saved = exp.object.get("baseline") orelse return error.NoBaseline;
    if (saved != .object) return error.NoBaseline;
    const source = saved.object.get("source") orelse return error.NoBaseline;
    if (source == .array) {
        for (source.array.items) |part| if (part != .string) return error.InvalidNotebook;
    } else if (source != .string) return error.InvalidNotebook;
    // Validate the persisted source before it becomes document text.
    var check: Value = .{ .object = .empty };
    try check.object.put(a, "source", source);
    const restored = try notebookSource(a, check);
    if (!std.unicode.utf8ValidateSlice(restored)) return error.InvalidNotebook;
    try values[index].object.put(a, "source", source);
    try resetOutputs(a, &values[index]);
    return exportNotebook(allocator, a, root);
}

pub fn clearOutputs(allocator: Allocator, python: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const capsule = try readCapsule(a, python);
    const cells = try parseCellsWithCapsule(a, python, capsule);
    const root = try convert(a, python, cells, capsule);
    for ((try field(root, "cells")).array.items) |*cell| {
        if (try notebookKind(cell.*) == .code) try resetOutputs(a, cell);
    }
    return updatedPython(allocator, python, cells, root, capsule);
}

const fixture =
    \\{"nbformat":4,"nbformat_minor":5,"custom":{"future":[1,true,null]},"metadata":{"language_info":{"name":"python"},"unknown":"✓"},"cells":[{"cell_type":"code","id":"alpha","metadata":{"tags":["keep"]},"source":["x = 'λ'\n","# %% literal\n","s = '''\n# %%\n'''\n","# nitro-literal: genuine\n","x"],"outputs":[{"output_type":"display_data","data":{"image/png":"AA==","text/plain":["λ"]},"metadata":{"unknown":true}}],"execution_count":7,"extra":42},{"cell_type":"markdown","id":"beta","metadata":{},"source":["# title\n","\n","tail"],"attachments":{"picture":{"image/png":"AQ=="}}},{"cell_type":"raw","metadata":{},"source":""},{"cell_type":"code","metadata":{},"source":[],"outputs":[],"execution_count":null}]}
;

fn expectJsonEqual(allocator: Allocator, left: []const u8, right: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try parseJson(a, left);
    const r = try parseJson(a, right);
    try expectValueEqual(l, r);
}

fn expectValueEqual(left: Value, right: Value) anyerror!void {
    const t = std.testing;
    try t.expectEqual(std.meta.activeTag(left), std.meta.activeTag(right));
    switch (left) {
        .object => |obj| {
            try t.expectEqual(obj.count(), right.object.count());
            var it = obj.iterator();
            while (it.next()) |entry| try expectValueEqual(entry.value_ptr.*, right.object.get(entry.key_ptr.*) orelse return error.TestExpectedEqual);
        },
        .array => |arr| {
            try t.expectEqual(arr.items.len, right.array.items.len);
            for (arr.items, right.array.items) |l, r| try expectValueEqual(l, r);
        },
        .string => |s| try t.expectEqualStrings(s, right.string),
        .number_string => |s| try t.expectEqualStrings(s, right.number_string),
        .integer => |n| try t.expectEqual(n, right.integer),
        .float => |n| try t.expectEqual(n, right.float),
        .bool => |b| try t.expectEqual(b, right.bool),
        .null => {},
    }
}

test "notebook self contained projection preserves every JSON field and source representation" {
    const a = std.testing.allocator;
    const python = try toPython(a, fixture);
    defer a.free(python);
    const cells = try parseCells(a, python);
    defer freeCells(a, cells);
    try std.testing.expectEqual(@as(usize, 4), cells.len);
    try std.testing.expect(std.mem.indexOf(u8, python, "# nitro-literal: # %% literal") != null);
    const code = try cellSource(a, python, cells[0]);
    defer a.free(code);
    try std.testing.expectEqualStrings("x = 'λ'\n# %% literal\ns = '''\n# %%\n'''\n# nitro-literal: genuine\nx", code);
    const markdown = try cellSource(a, python, cells[1]);
    defer a.free(markdown);
    try std.testing.expectEqualStrings("# title\n\ntail", markdown);
    const json = try toNotebook(a, python);
    defer a.free(json);
    try expectJsonEqual(a, fixture, json);
}

test "notebook reorder retains identities and edited code clears only execution data" {
    const a = std.testing.allocator;
    const python = try toPython(a, fixture);
    defer a.free(python);
    const cells = try parseCells(a, python);
    defer freeCells(a, cells);
    var edited: std.ArrayList(u8) = .empty;
    defer edited.deinit(a);
    try edited.appendSlice(a, python[cells[1].marker_start..cells[2].marker_start]);
    try edited.appendSlice(a, python[cells[0].marker_start..cells[0].source_start]);
    try edited.appendSlice(a, "x = 99\n");
    try edited.appendSlice(a, python[cells[2].marker_start..]);
    const json = try toNotebook(a, edited.items);
    defer a.free(json);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const root = try parseJson(arena.allocator(), json);
    const result = (try field(root, "cells")).array.items;
    try std.testing.expectEqualStrings("beta", (try field(result[0], "id")).string);
    try std.testing.expectEqualStrings("alpha", (try field(result[1], "id")).string);
    try std.testing.expectEqualStrings("x = 99", (try field(result[1], "source")).string);
    try std.testing.expectEqual(@as(usize, 0), (try field(result[1], "outputs")).array.items.len);
    try std.testing.expect(try field(result[1], "execution_count") == .null);
    try std.testing.expectEqual(@as(i64, 42), int(try field(result[1], "extra")).?);
    try std.testing.expect(try field(result[0], "attachments") == .object);
}

test "ordinary Python percent markdown triple quote guards and new cells" {
    const a = std.testing.allocator;
    const plain = "s = \"\"\"\n# %%\n\"\"\"\n# %% [markdown]\n# title\n#\n# tail\n# %%\nx = 2";
    const cells = try parseCells(a, plain);
    defer freeCells(a, cells);
    try std.testing.expectEqual(@as(usize, 3), cells.len);
    const md = try cellSource(a, plain, cells[1]);
    defer a.free(md);
    try std.testing.expectEqualStrings("title\n\ntail\n", md);
    const json = try toNotebook(a, plain);
    defer a.free(json);
    const python = try toPython(a, json);
    defer a.free(python);
    const again = try toNotebook(a, python);
    defer a.free(again);
    try expectJsonEqual(a, json, again);
}

test "notebook output update preserves readable bytes and rich MIME values" {
    const a = std.testing.allocator;
    const python = try toPython(a, fixture);
    defer a.free(python);
    const outputs = "[{\"output_type\":\"execute_result\",\"execution_count\":19,\"metadata\":{},\"data\":{\"application/json\":{\"a\":[1,2]},\"text/plain\":\"résultat\"}}]";
    const updated = try applyOutputs(a, python, 0, outputs, 19);
    defer a.free(updated);
    try std.testing.expectEqualStrings(python[0..capsuleStart(python).?], updated[0..capsuleStart(updated).?]);
    const json = try toNotebook(a, updated);
    defer a.free(json);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const root = try parseJson(arena.allocator(), json);
    const cell = (try field(root, "cells")).array.items[0];
    try std.testing.expectEqual(@as(i64, 19), int(try field(cell, "execution_count")).?);
    try expectValueEqual(try parseJson(arena.allocator(), outputs), try field(cell, "outputs"));
    const cleared = try clearOutputs(a, updated);
    defer a.free(cleared);
    const cleared_json = try toNotebook(a, cleared);
    defer a.free(cleared_json);
    const cleared_root = try parseJson(arena.allocator(), cleared_json);
    try std.testing.expectEqual(@as(usize, 0), (try field((try field(cleared_root, "cells")).array.items[0], "outputs")).array.items.len);
}

test "invalid capsules unsupported formats and non Python kernels fail explicitly" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidNotebookCapsule, toNotebook(a, "# nitro-notebook-v1: !bad\n"));
    try std.testing.expectError(error.UnsupportedNotebookCapsule, toNotebook(a, "# nitro-notebook-v2: e30=\n"));
    try std.testing.expectError(error.MissingNotebookCapsule, toNotebook(a, "# %% nitro-cell=0\nx\n"));
    try std.testing.expectError(error.UnsupportedNotebookFormat, toPython(a, "{\"nbformat\":3,\"nbformat_minor\":0}"));
    try std.testing.expectError(error.NonPythonNotebook, toPython(a, "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{\"kernelspec\":{\"name\":\"julia\",\"language\":\"julia\"}},\"cells\":[]}"));
    try std.testing.expectError(error.InvalidNotebookJson, toPython(a, "{"));
}

test "unfinished first inserted cell cannot absorb an empty notebook's preservation footer" {
    const a = std.testing.allocator;
    const footer = try toPython(a, "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{\"keep\":true},\"cells\":[]}");
    defer a.free(footer);
    const python = try std.mem.concat(a, u8, &.{ "# %%\ns = \"\"\"\n", footer });
    defer a.free(python);
    const json = try toNotebook(a, python);
    defer a.free(json);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const root = try parseJson(arena.allocator(), json);
    try expectValueEqual(.{ .bool = true }, (try field(root, "metadata")).object.get("keep").?);
    const cells = (try field(root, "cells")).array.items;
    try std.testing.expectEqual(@as(usize, 1), cells.len);
    try std.testing.expectEqualStrings("s = \"\"\"\n", (try field(cells[0], "source")).string);
}

test "empty notebooks and exact trailing newlines remain distinct" {
    const a = std.testing.allocator;
    const json = "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{},\"cells\":[{\"cell_type\":\"markdown\",\"metadata\":{},\"source\":\"a\\n\\n\"},{\"cell_type\":\"raw\",\"metadata\":{},\"source\":\"\\n\"},{\"cell_type\":\"code\",\"metadata\":{},\"source\":\"\",\"outputs\":[],\"execution_count\":null}]}";
    const python = try toPython(a, json);
    defer a.free(python);
    const back = try toNotebook(a, python);
    defer a.free(back);
    try expectJsonEqual(a, json, back);
    const empty = "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{},\"cells\":[]}";
    const empty_python = try toPython(a, empty);
    defer a.free(empty_python);
    const cells = try parseCells(a, empty_python);
    defer freeCells(a, cells);
    try std.testing.expectEqual(@as(usize, 0), cells.len);
    const empty_back = try toNotebook(a, empty_python);
    defer a.free(empty_back);
    try expectJsonEqual(a, empty, empty_back);
}

test "new and deleted projection cells retain notebook metadata and reject duplicate identities" {
    const a = std.testing.allocator;
    const python = try toPython(a, fixture);
    defer a.free(python);
    const cells = try parseCells(a, python);
    defer freeCells(a, cells);
    var edited: std.ArrayList(u8) = .empty;
    defer edited.deinit(a);
    try edited.appendSlice(a, python[cells[1].marker_start..capsuleStart(python).?]);
    try edited.appendSlice(a, "# %%\nnew_value = 3\n");
    try edited.appendSlice(a, python[capsuleStart(python).?..]);
    const json = try toNotebook(a, edited.items);
    defer a.free(json);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const root = try parseJson(arena.allocator(), json);
    const result = (try field(root, "cells")).array.items;
    try std.testing.expectEqual(@as(usize, 4), result.len);
    try std.testing.expectEqualStrings("beta", (try field(result[0], "id")).string);
    try std.testing.expectEqualStrings("new_value = 3\n", (try field(result[3], "source")).string);
    try std.testing.expect(try field(root, "custom") == .object);
    const rerendered = try applyOutputs(a, edited.items, 3, "[]", 1);
    defer a.free(rerendered);
    const new_cells = try parseCells(a, rerendered);
    defer freeCells(a, new_cells);
    try std.testing.expectEqual(@as(usize, 4), new_cells.len);
    var duplicate: std.ArrayList(u8) = .empty;
    defer duplicate.deinit(a);
    try duplicate.appendSlice(a, python[0..cells[1].marker_start]);
    try duplicate.appendSlice(a, python);
    try std.testing.expectError(error.DuplicateCellIdentity, toNotebook(a, duplicate.items));
    try std.testing.expectError(error.InvalidNotebookCapsule, toNotebook(a, "# nitro-notebook-v1: eyJ2ZXJzaW9uIjoxfQ==\n"));
}

test "unclosed Python strings cannot absorb exported cell boundaries and numbers retain precision" {
    const a = std.testing.allocator;
    const json = "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{\"precision\":0.12345678901234567890123456789},\"cells\":[{\"cell_type\":\"code\",\"metadata\":{},\"source\":\"s = '''\\n# %% nitro-cell=1\\n# nitro-notebook-v1: literal\\n\",\"outputs\":[],\"execution_count\":null},{\"cell_type\":\"code\",\"metadata\":{},\"source\":\"z = 1\",\"outputs\":[],\"execution_count\":null}]}";
    const python = try toPython(a, json);
    defer a.free(python);
    const cells = try parseCells(a, python);
    defer freeCells(a, cells);
    try std.testing.expectEqual(@as(usize, 2), cells.len);
    const back = try toNotebook(a, python);
    defer a.free(back);
    try expectJsonEqual(a, json, back);
    const ordinary = "s = '''\n# nitro-notebook-v1: not metadata\n# %%\n'''\nx";
    try std.testing.expect(capsuleStart(ordinary) == null);
    const ordinary_json = try toNotebook(a, ordinary);
    defer a.free(ordinary_json);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const root = try parseJson(arena.allocator(), ordinary_json);
    try std.testing.expectEqualStrings(ordinary, (try field((try field(root, "cells")).array.items[0], "source")).string);
}

test "lexical scanner tracks modulo continuation without interpreting strings or comments" {
    const t = std.testing;
    var lex: Lex = .{};
    lex.scan("result = (10");
    try t.expectEqual(@as(usize, 1), lex.bracket_depth);
    lex.scan("    % 3)");
    try t.expectEqual(@as(usize, 0), lex.bracket_depth);
    lex.scan("result = 10 \\");
    try t.expect(lex.continued);
    lex.scan("    % 3");
    try t.expect(!lex.continued);
    lex.scan("s = '( [{ )' # \\");
    try t.expectEqual(@as(usize, 0), lex.bracket_depth);
    try t.expect(!lex.continued);
    lex.scan("s = '''");
    lex.scan("( # \\");
    try t.expectEqual(@as(usize, 0), lex.bracket_depth);
    try t.expect(!lex.continued);
    lex.scan("'''");
    try t.expectEqual(@as(u8, 0), lex.quote);
}

test "edited triple quoted footer lookalike does not replace terminal preservation capsule" {
    const a = std.testing.allocator;
    const initial = "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{},\"cells\":[{\"cell_type\":\"code\",\"metadata\":{},\"source\":\"\",\"outputs\":[],\"execution_count\":null}]}";
    const python = try toPython(a, initial);
    defer a.free(python);
    const cells = try parseCells(a, python);
    defer freeCells(a, cells);
    const source = "s = '''\n# nitro-notebook-v1: literal\n'''\n";
    var edited: std.ArrayList(u8) = .empty;
    defer edited.deinit(a);
    try edited.appendSlice(a, python[0..cells[0].source_start]);
    try edited.appendSlice(a, source);
    try edited.appendSlice(a, python[cells[0].source_start..]);
    const json = try toNotebook(a, edited.items);
    defer a.free(json);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const root = try parseJson(arena.allocator(), json);
    try std.testing.expectEqualStrings(source, (try field((try field(root, "cells")).array.items[0], "source")).string);
    const malformed = "# %% nitro-cell=0\ns = '''\n# nitro-notebook-v1: !bad\n";
    try std.testing.expectError(error.InvalidNotebookCapsule, toNotebook(a, malformed));
}

test "explicit Python language accepts custom kernel names without accepting contradictory languages" {
    const a = std.testing.allocator;
    const json = "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{\"language_info\":{\"name\":\"python\"},\"kernelspec\":{\"name\":\"analysis-env\",\"display_name\":\"Python analysis\"}},\"cells\":[]}";
    const python = try toPython(a, json);
    defer a.free(python);
    const back = try toNotebook(a, python);
    defer a.free(back);
    try expectJsonEqual(a, json, back);
    const contradictory = "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{\"language_info\":{\"name\":\"python\"},\"kernelspec\":{\"name\":\"analysis-env\",\"language\":\"julia\"}},\"cells\":[]}";
    try std.testing.expectError(error.NonPythonNotebook, toPython(a, contradictory));
}

test "markdown and raw transitions to code remove attachments but retain unrelated metadata" {
    const a = std.testing.allocator;
    const initial = "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{},\"cells\":[{\"cell_type\":\"markdown\",\"metadata\":{\"tag\":\"keep\"},\"source\":\"\",\"attachments\":{\"pic\":{\"image/png\":\"AA==\"}},\"future\":42},{\"cell_type\":\"raw\",\"metadata\":{},\"source\":\"\",\"attachments\":{\"pic\":{\"image/png\":\"AQ==\"}},\"future\":43}]}";
    const python = try toPython(a, initial);
    defer a.free(python);
    const cells = try parseCells(a, python);
    defer freeCells(a, cells);
    var edited: std.ArrayList(u8) = .empty;
    defer edited.deinit(a);
    const replacement = try std.fmt.allocPrint(a, "# %% nitro-cell={s}\nx = 1\n# %% nitro-cell={s}\ny = 2\n", .{ cells[0].id, cells[1].id });
    defer a.free(replacement);
    try edited.appendSlice(a, replacement);
    try edited.appendSlice(a, python[capsuleStart(python).?..]);
    const json = try toNotebook(a, edited.items);
    defer a.free(json);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const root = try parseJson(arena.allocator(), json);
    for ((try field(root, "cells")).array.items, 0..) |cell, i| {
        try std.testing.expect(cell.object.get("attachments") == null);
        try std.testing.expectEqual(@as(i64, @intCast(42 + i)), int(try field(cell, "future")).?);
        try std.testing.expect(try field(cell, "execution_count") == .null);
        try std.testing.expectEqual(@as(usize, 0), (try field(cell, "outputs")).array.items.len);
    }
}

test "standalone Python and notebook roundtrip preserve strings containing reserved comment lines" {
    const a = std.testing.allocator;
    const source = "literal = '''start\n# %%\n# %% nitro-cell=0\n# %% nitro-cell=n0-7\n# nitro-literal: literal\n# nitro-notebook-v1: not metadata\nend'''\nassert literal == 'start\\n# %%\\n# %% nitro-cell=0\\n# %% nitro-cell=n0-7\\n# nitro-literal: literal\\n# nitro-notebook-v1: not metadata\\nend'\nprint('literal-ok')\n";
    const cells = [_]struct {
        cell_type: []const u8 = "code",
        id: []const u8 = "literal",
        metadata: Value = .{ .object = .empty },
        source: []const u8,
        execution_count: ?i64 = null,
        outputs: []const Value = &.{},
    }{.{ .source = source }};
    const json = try std.json.Stringify.valueAlloc(a, .{ .nbformat = 4, .nbformat_minor = 5, .metadata = Value{ .object = .empty }, .cells = cells }, .{});
    defer a.free(json);
    const python = try toPython(a, json);
    defer a.free(python);
    const execution = std.process.run(a, std.testing.io, .{
        .argv = &.{ "python3", "-I", "-B", "-c", python },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }) catch |err| {
        if (err == error.FileNotFound) return error.SkipZigTest;
        return err;
    };
    defer a.free(execution.stdout);
    defer a.free(execution.stderr);
    try std.testing.expect(execution.term == .exited and execution.term.exited == 0);
    try std.testing.expectEqualStrings("literal-ok\n", execution.stdout);
    const restored = try toNotebook(a, python);
    defer a.free(restored);
    const parsed = try std.json.parseFromSlice(Value, a, restored, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(source, parsed.value.object.get("cells").?.array.items[0].object.get("source").?.string);
}

test "experiment baseline survives source edits, output clearing and Python roundtrip" {
    const a = std.testing.allocator;
    const input = "# %%\nx = 1\n# %%\nprint(x)\n";
    const run = try applyOutputs(a, input, 1, "[{\"output_type\":\"stream\",\"name\":\"stdout\",\"text\":\"1\\n\"}]", 1);
    defer a.free(run);
    const stamped = try stampExecution(a, run, 1, 37);
    defer a.free(stamped);
    const pinned = try baseline(a, stamped, 1, true);
    defer a.free(pinned);
    const edited = try std.mem.replaceOwned(u8, a, pinned, "x = 1", "x = 2");
    defer a.free(edited);
    const cleared = try clearOutputs(a, edited);
    defer a.free(cleared);
    const json = try toNotebook(a, cleared);
    defer a.free(json);
    const parsed = try std.json.parseFromSlice(Value, a, json, .{});
    defer parsed.deinit();
    const values = parsed.value.object.get("cells").?.array.items;
    const exp = values[1].object.get("metadata").?.object.get(experiment_key).?;
    try std.testing.expect(exp.object.get("duration_ms") == null);
    try std.testing.expectEqual(@as(i64, 37), exp.object.get("baseline").?.object.get("duration_ms").?.integer);
    try std.testing.expectEqual(@as(usize, 1), exp.object.get("baseline").?.object.get("outputs").?.array.items.len);
    const prior = try std.fmt.parseInt(u64, exp.object.get("baseline").?.object.get("upstream").?.string, 16);
    try std.testing.expect(prior != prefixHash(values, 1));
    const restored = try toPython(a, json);
    defer a.free(restored);
    const again = try toNotebook(a, restored);
    defer a.free(again);
    try expectJsonEqual(a, json, again);
    const removed = try baseline(a, restored, 1, false);
    defer a.free(removed);
    const removed_json = try toNotebook(a, removed);
    defer a.free(removed_json);
    const rp = try std.json.parseFromSlice(Value, a, removed_json, .{});
    defer rp.deinit();
    try std.testing.expect(rp.value.object.get("cells").?.array.items[1].object.get("metadata").?.object.get(experiment_key).?.object.get("baseline") == null);
}

test "foreign experiment metadata cannot prevent execution output persistence" {
    const a = std.testing.allocator;
    const python = try toPython(a, "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{},\"cells\":[{\"cell_type\":\"code\",\"metadata\":{\"nitro.experiment.v1\":\"foreign\"},\"source\":\"print(1)\\n\",\"outputs\":[],\"execution_count\":null}]}");
    defer a.free(python);
    const updated = try applyRecordedOutputs(a, python, 0, "[{\"output_type\":\"stream\",\"name\":\"stdout\",\"text\":\"1\\n\"}]", 1, 8);
    defer a.free(updated);
    const json = try toNotebook(a, updated);
    defer a.free(json);
    const parsed = try std.json.parseFromSlice(Value, a, json, .{});
    defer parsed.deinit();
    const cell = parsed.value.object.get("cells").?.array.items[0];
    try std.testing.expectEqualStrings("foreign", cell.object.get("metadata").?.object.get(experiment_key).?.string);
    try std.testing.expectEqual(@as(i64, 1), cell.object.get("execution_count").?.integer);
    try std.testing.expectEqual(@as(usize, 1), cell.object.get("outputs").?.array.items.len);
}

test "restore pinned source clears current output and keeps baseline" {
    const a = std.testing.allocator;
    const initial = try applyRecordedOutputs(a, "# %%\nscore = 1\n", 0, "[{\"output_type\":\"stream\",\"name\":\"stdout\",\"text\":\"1\\n\"}]", 1, 8);
    defer a.free(initial);
    const pin = try baseline(a, initial, 0, true);
    defer a.free(pin);
    const edit = try std.mem.replaceOwned(u8, a, pin, "score = 1", "score = 2");
    defer a.free(edit);
    const restored = try restoreBaseline(a, edit, 0);
    defer a.free(restored);
    const json = try toNotebook(a, restored);
    defer a.free(json);
    const parsed = try std.json.parseFromSlice(Value, a, json, .{});
    defer parsed.deinit();
    const cell = parsed.value.object.get("cells").?.array.items[0];
    const text = try notebookSource(a, cell);
    if (cell.object.get("source").? == .array) a.free(text);
    try std.testing.expectEqualStrings("score = 1\n", text);
    try std.testing.expect(cell.object.get("execution_count").? == .null);
    try std.testing.expectEqual(@as(usize, 0), cell.object.get("outputs").?.array.items.len);
    try std.testing.expect(cell.object.get("metadata").?.object.get(experiment_key).?.object.get("baseline") != null);
}
