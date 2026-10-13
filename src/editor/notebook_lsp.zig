//! Python tooling sees comments where Jupyter owns the syntax. The editor's
//! source and its byte index remain untouched; server positions still use the
//! same line/UTF-16 columns. No notebook code or metadata executes here.
const std = @import("std");
const codec = @import("notebook.zig");

pub fn needsProjection(uri: []const u8, source: []const u8) bool {
    if (std.ascii.endsWithIgnoreCase(uri, ".ipynb.nitro.py") or codec.capsuleStart(source) != null) return true;
    return hasCellMarkers(source);
}

pub fn hasCellMarkers(source: []const u8) bool {
    var lex: codec.Lex = .{};
    var pos: usize = 0;
    while (pos < source.len) {
        const end = std.mem.indexOfScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = source[pos..end];
        if (lex.quote == 0 and isMarker(line)) return true;
        lex.scan(line);
        pos = if (end < source.len) end + 1 else end;
    }
    return false;
}

/// True for ordinary Python source; false for Jupyter-owned syntax/metadata.
/// Used for native parser diagnostics, independently of server readiness.
pub fn nativeLine(source: []const u8, offset: usize) bool {
    var scan: Scan = .{};
    const footer = codec.capsuleStart(source);
    var pos: usize = 0;
    while (pos < source.len) {
        const end = std.mem.indexOfScalarPos(u8, source, pos, '\n') orelse source.len;
        if (footer) |start| if (pos >= start) return false;
        const ignored = scan.line(source[pos..end]);
        if (offset <= end) return !ignored;
        pos = if (end < source.len) end + 1 else end;
    }
    return !scan.footer and !scan.cell_magic;
}

/// A top-level final expression is the cell's displayed result. Comments and
/// blank rows may follow it; statements in a function or before another
/// statement retain the ordinary unused-expression diagnostic.
pub fn isCellResult(source: []const u8, start: usize, end: usize) bool {
    if (start >= source.len or end > source.len or end < start) return false;
    const line_start = if (std.mem.lastIndexOfScalar(u8, source[0..start], '\n')) |newline| newline + 1 else 0;
    if (start != line_start or !nativeLine(source, start)) return false;
    var scan: Scan = .{};
    var pos: usize = 0;
    while (pos < start) {
        const row_end = std.mem.indexOfScalarPos(u8, source, pos, '\n') orelse source.len;
        _ = scan.line(source[pos..row_end]);
        pos = if (row_end < source.len) row_end + 1 else row_end;
    }
    if (scan.lex.quote != 0 or scan.lex.bracket_depth != 0 or scan.lex.continued) return false;
    const footer = codec.capsuleStart(source) orelse source.len;
    pos = end;
    while (pos < footer) {
        const row_end = std.mem.indexOfScalarPos(u8, source, pos, '\n') orelse footer;
        const row = std.mem.trim(u8, source[pos..@min(row_end, footer)], " \t\r");
        if (isMarker(row)) return true;
        if (row.len != 0 and row[0] != '#') return false;
        pos = if (row_end < footer) row_end + 1 else footer;
    }
    return true;
}

pub fn project(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const footer = codec.capsuleStart(source);
    try out.ensureTotalCapacity(allocator, footer orelse source.len);
    var scan: Scan = .{};
    var pos: usize = 0;
    while (pos < source.len) {
        const end = std.mem.indexOfScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = source[pos..end];
        const at_footer = if (footer) |start| pos >= start else false;
        const ignored = if (at_footer) true else scan.line(line);
        if (at_footer or scan.footer) {
            // The preservation capsule is not editable Python and may hold
            // large image bundles. Keep its line, never send its payload.
            try out.append(allocator, '#');
        } else if (ignored and line.len != 0) {
            // Comment the first codepoint, retaining its UTF-16 width even
            // when a cell-magic body starts with an astral Unicode character.
            const length = std.unicode.utf8ByteSequenceLength(line[0]) catch 1;
            const available = @min(@as(usize, length), line.len);
            try out.append(allocator, '#');
            if (length == 4) try out.append(allocator, ' ');
            try out.appendSlice(allocator, line[available..]);
        } else try out.appendSlice(allocator, line);
        if (end < source.len) try out.append(allocator, '\n');
        pos = if (end < source.len) end + 1 else end;
    }
    return out.toOwnedSlice(allocator);
}

fn isMarker(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "# %%") and
        (line.len == 4 or line[4] == ' ' or line[4] == '\t' or line[4] == '\r');
}

pub const Scan = struct {
    lex: codec.Lex = .{},
    cell_magic: bool = false,
    footer: bool = false,
    markdown: bool = false,
    owned_namespace: ?[]const u8 = null,
    pub fn line(self: *Scan, source: []const u8) bool {
        if (self.footer) return true;
        const namespace = codec.markerNamespace(source);
        const owned_marker = if (namespace) |n| if (self.owned_namespace) |owned| std.mem.eql(u8, n, owned) else false else false;
        if (self.lex.quote == 0 or self.cell_magic or owned_marker) {
            if (std.mem.startsWith(u8, source, "# nitro-notebook-")) {
                self.footer = true;
                return true;
            }
            if (isMarker(source)) {
                if (self.owned_namespace == null) self.owned_namespace = namespace;
                const tail = std.mem.trim(u8, source[4..], " \t\r");
                self.markdown = std.mem.startsWith(u8, tail, "[markdown]") or std.mem.startsWith(u8, tail, "[raw]");
                self.cell_magic = false;
                self.lex = .{};
                return true;
            }
            if (self.cell_magic or self.markdown) return true;
            const text = std.mem.trimStart(u8, source, " \t");
            if (self.lex.bracket_depth == 0 and !self.lex.continued and
                text.len > 0 and (text[0] == '%' or text[0] == '!'))
            {
                self.cell_magic = std.mem.startsWith(u8, text, "%%");
                return true;
            }
        }
        self.lex.scan(source);
        return false;
    }
};

test "Jupyter syntax ownership does not conceal real Python errors or strings" {
    const source = "# %% nitro-cell=n0-0\n%matplotlib inline\ninvalid python here\ntext = \"\"\"\n%not_a_magic\n# %%\n# %% nitro-cell=n1-0\n%still_a_string\n# nitro-notebook-v1: string text\n\"\"\"\n# %% nitro-cell=n0-1\n%%bash\n😀 shell text\n# %% nitro-cell=n0-2\nreal_python_error\n# nitro-notebook-v1: metadata\n";
    const t = std.testing;
    try t.expect(!nativeLine(source, std.mem.indexOf(u8, source, "%matplotlib").?));
    try t.expect(nativeLine(source, std.mem.indexOf(u8, source, "invalid python").?));
    try t.expect(nativeLine(source, std.mem.indexOf(u8, source, "%not_a_magic").?));
    try t.expect(nativeLine(source, std.mem.indexOf(u8, source, "%still_a_string").?));
    try t.expect(nativeLine(source, std.mem.indexOf(u8, source, "# nitro-notebook-v1: string text").?));
    try t.expect(!nativeLine(source, std.mem.indexOf(u8, source, "😀").?));
    try t.expect(nativeLine(source, std.mem.indexOf(u8, source, "real_python_error").?));
    try t.expect(!nativeLine(source, std.mem.indexOf(u8, source, "# nitro-notebook-v1: metadata").?));
}

test "only the final top-level expression in each notebook cell is a result" {
    const source = "# %%\nunused\nvalue = 1\nvalue\n# comment\n\n# %%\ndef f():\n    value\n# %%\nvalue;\n";
    const unused = std.mem.indexOf(u8, source, "unused").?;
    try std.testing.expect(!isCellResult(source, unused, unused + 6));
    const result = std.mem.indexOf(u8, source, "\nvalue\n").? + 1;
    try std.testing.expect(isCellResult(source, result, result + 5));
    const nested = std.mem.indexOf(u8, source, "    value").? + 4;
    try std.testing.expect(!isCellResult(source, nested, nested + 5));
    const silent = std.mem.indexOf(u8, source, "value;").?;
    try std.testing.expect(!isCellResult(source, silent, silent + 5));
}

test "notebook projection preserves modulo continuations and omits unfinished-cell capsules" {
    const a = std.testing.allocator;
    const source = "# %%\nresult = (10\n    % 3)\n# %%\nvalue = 10 \\\n    % 3\n";
    const projected = try project(a, source);
    defer a.free(projected);
    try std.testing.expectEqualStrings(source, projected);
    try std.testing.expect(nativeLine(source, std.mem.indexOf(u8, source, "% 3").?));
    const ordinary = "s = \"\"\"\n# %%\n\"\"\"\nresult = (10\n    % 3)\n";
    try std.testing.expect(!needsProjection("file:///ordinary.py", ordinary));
    const original = "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{},\"cells\":[{\"cell_type\":\"code\",\"id\":\"a\",\"metadata\":{},\"source\":\"text = \\\"\\\"\\\"\",\"execution_count\":null,\"outputs\":[]}]}";
    const exported = try codec.toPython(a, original);
    defer a.free(exported);
    const mirror = try project(a, exported);
    defer a.free(mirror);
    try std.testing.expect(std.mem.indexOf(u8, mirror, "nitro-notebook-v1") == null);
    try std.testing.expect(std.mem.indexOf(u8, mirror, "text = \"\"\"") != null);
}
