//! Python indentation is a lexical structure, independent of caret columns.
//! Track logical statements, bracket nesting, strings and comments; only a
//! suite's colon opens a block. No regular expressions or line-end guesses.
const std = @import("std");
pub const width = 4;

pub const Prefix = struct { start: usize, end: usize, columns: usize };

pub fn prefix(text: []const u8, cursor: usize) Prefix {
    var start = @min(cursor, text.len);
    while (start > 0 and text[start - 1] != '\n') start -= 1;
    var end = start;
    var column_count: usize = 0;
    while (end < text.len and (text[end] == ' ' or text[end] == '\t')) : (end += 1) {
        column_count += if (text[end] == '\t') width - column_count % width else 1;
    }
    return .{ .start = start, .end = end, .columns = column_count };
}

pub fn lineEnd(text: []const u8, cursor: usize) usize {
    return std.mem.indexOfScalarPos(u8, text, @min(cursor, text.len), '\n') orelse text.len;
}

/// Whitespace-only line: its own column is not indentation the user chose.
pub fn blankLine(text: []const u8, cursor: usize) bool {
    const start = prefix(text, cursor).start;
    for (text[start..lineEnd(text, start)]) |ch| {
        if (ch != ' ' and ch != '\t' and ch != '\r') return false;
    }
    return true;
}

fn suiteKeyword(word: []const u8) bool {
    for ([_][]const u8{ "def", "class", "if", "elif", "else", "for", "while", "try", "except", "finally", "with", "match", "case" }) |keyword| {
        if (std.mem.eql(u8, word, keyword)) return true;
    }
    return false;
}

pub fn columns(text: []const u8, cursor: usize) usize {
    const at = @min(cursor, text.len);
    const leading = prefix(text, at);
    if (blankLine(text, at)) {
        // Literal contents are data, not code structure: keep the line's own
        // whitespace there. Otherwise an empty line continues the previous
        // non-blank statement instead of copying its (often outer) column.
        if (inLiteral(text, leading.start)) return leading.columns;
        var start = leading.start;
        while (start > 0) {
            const end = start - 1;
            const previous = if (std.mem.lastIndexOfScalar(u8, text[0..end], '\n')) |newline| newline + 1 else 0;
            if (!blankLine(text, previous)) return columns(text, end);
            start = previous;
        }
        return 0;
    }
    // Enter anywhere in a line's prefix preserves its entire indentation.
    if (at <= leading.end) return leading.columns;
    var i: usize = 0;
    var quote: u8 = 0;
    var triple = false;
    var depth: usize = 0;
    var statement_indent: usize = 0;
    var statement_started = false;
    var suite = false;
    var colon = false;
    var escaped_newline = false;
    while (i < at) {
        const ch = text[i];
        if (quote != 0) {
            if (ch == '\\') {
                i = @min(i + 2, at);
                continue;
            }
            if (ch == quote and (!triple or (i + 2 < at and text[i + 1] == quote and text[i + 2] == quote))) {
                i += if (triple) @as(usize, 3) else 1;
                quote = 0;
            } else i += 1;
            continue;
        }
        switch (ch) {
            ' ', '\t', '\r' => i += 1,
            '#' => {
                while (i < at and text[i] != '\n') i += 1;
            },
            '\n' => {
                if (depth == 0 and !escaped_newline) {
                    statement_started = false;
                    suite = false;
                    colon = false;
                }
                escaped_newline = false;
                i += 1;
            },
            '\\' => {
                escaped_newline = i + 1 < text.len and text[i + 1] == '\n';
                i += 1;
            },
            else => {
                if (!statement_started) {
                    statement_indent = prefix(text, i).columns;
                    statement_started = true;
                    var word_end = i;
                    while (word_end < at and std.ascii.isAlphabetic(text[word_end])) word_end += 1;
                    const word = text[i..word_end];
                    if (std.mem.eql(u8, word, "async")) {
                        i = word_end;
                        while (i < at and (text[i] == ' ' or text[i] == '\t')) i += 1;
                        word_end = i;
                        while (word_end < at and std.ascii.isAlphabetic(text[word_end])) word_end += 1;
                        suite = suiteKeyword(text[i..word_end]);
                    } else suite = suiteKeyword(word);
                    if (word_end > i) {
                        i = word_end;
                        continue;
                    }
                }
                if (ch == '\'' or ch == '"') {
                    quote = ch;
                    triple = i + 2 < at and text[i + 1] == ch and text[i + 2] == ch;
                    i += if (triple) @as(usize, 3) else 1;
                    colon = false;
                    continue;
                }
                if (ch == '(' or ch == '[' or ch == '{') depth += 1;
                if (ch == ')' or ch == ']' or ch == '}') depth -|= 1;
                colon = ch == ':' and depth == 0 and suite;
                i += 1;
            },
        }
    }
    if (quote != 0) return leading.columns;
    if (depth > 0 or escaped_newline) return statement_indent + width;
    if (colon) return statement_indent + width;
    // Closing a multiline expression returns to its statement's indent.
    return if (statement_started) statement_indent else leading.columns;
}

pub fn write(text: []const u8, cursor: usize, out: []u8) []const u8 {
    const count = @min(std.math.divCeil(usize, columns(text, cursor), width) catch 0, out.len);
    @memset(out[0..count], '\t');
    return out[0..count];
}

/// Track multiline literals so indentation conversion never edits their data.
const Quotes = struct {
    quote: u8 = 0,
    triple: bool = false,
    depth: usize = 0,
    fn feed(self: *Quotes, line: []const u8) void {
        var i: usize = 0;
        while (i < line.len) {
            const ch = line[i];
            if (self.quote != 0) {
                if (ch == '\\') {
                    i = @min(i + 2, line.len);
                    continue;
                }
                if (ch == self.quote and (!self.triple or (i + 2 < line.len and line[i + 1] == ch and line[i + 2] == ch))) {
                    i += if (self.triple) @as(usize, 3) else 1;
                    self.quote = 0;
                    continue;
                }
            } else {
                if (ch == '#') break;
                if (ch == '(' or ch == '[' or ch == '{') self.depth += 1;
                if (ch == ')' or ch == ']' or ch == '}') self.depth -|= 1;
                if (ch == '\'' or ch == '"') {
                    self.quote = ch;
                    self.triple = i + 2 < line.len and line[i + 1] == ch and line[i + 2] == ch;
                    i += if (self.triple) @as(usize, 3) else 1;
                    continue;
                }
            }
            i += 1;
        }
    }
};

/// Root-module completion only: aliases, dotted members and imported symbols
/// remain the server's responsibility. Reuse literal tracking so a line inside
/// a multiline string cannot request the interpreter's module index.
pub fn modulePrefix(text: []const u8, cursor: usize) ?usize {
    const at = @min(cursor, text.len);
    const leading = prefix(text, at);
    if (at < leading.end) return null;
    var quotes: Quotes = .{};
    var lines = std.mem.splitScalar(u8, text[0..leading.start], '\n');
    while (lines.next()) |line| quotes.feed(line);
    if (quotes.quote != 0) return null;
    const line = text[leading.end..at];
    const keyword_end = std.mem.indexOfAny(u8, line, " \t") orelse return null;
    const keyword = line[0..keyword_end];
    const is_import = std.mem.eql(u8, keyword, "import");
    if (!is_import and !std.mem.eql(u8, keyword, "from")) return null;
    const body = line[keyword_end..];
    // Comments/literals cannot be module names. The prefix before the current
    // identifier must contain only whitespace (or a comma-separated import).
    if (std.mem.indexOfAny(u8, body, "#'\"\\") != null) return null;
    const entry_start = if (is_import)
        (if (std.mem.lastIndexOfScalar(u8, body, ',')) |comma| comma + 1 else 0)
    else
        0;
    const entry = std.mem.trimStart(u8, body[entry_start..], " \t");
    if (entry.len == 0) return at;
    if (!(std.ascii.isAlphabetic(entry[0]) or entry[0] == '_' or entry[0] >= 0x80)) return null;
    for (entry) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80)) return null;
    }
    return at - entry.len;
}

test "module completion is confined to root import names outside literals" {
    const t = std.testing;
    for ([_][]const u8{
        "import pytorch",
        "\timport pytorch",
        "import os, pytorch",
        "from pytorch",
        "# earlier comment\nimport pytorch",
        "value = '''literal\n'''\nfrom pytorch",
    }) |text| {
        const start = modulePrefix(text, text.len) orelse return error.ExpectedModulePrefix;
        try t.expectEqualStrings("pytorch", text[start..]);
    }
    try t.expectEqual(@as(?usize, 7), modulePrefix("import ", 7));
    try t.expectEqual(@as(?usize, 5), modulePrefix("from ", 5));
    // Caret inside a typo still targets its whole root identifier on acceptance.
    try t.expectEqual(@as(?usize, 7), modulePrefix("import pytorch_tail", 14));
    try t.expectEqual(@as(?usize, null), modulePrefix("\t import pytorch", 0));
    for ([_][]const u8{
        "import torch.nn",
        "import torch as pytorch",
        "from torch import pytorch",
        "from .pytorch",
        "from torch.pytorch",
        "import os # pytorch",
        "value = 'import pytorch",
        "value = '''literal\nimport pytorch",
        "\"\"\"doc\nfrom pytorch",
        "pytorch",
        "important pytorch",
        "from 123",
    }) |text| try t.expectEqual(@as(?usize, null), modulePrefix(text, text.len));
}

/// Convert leading indentation consistently across the document, preserving
/// literal contents. This is used by the explicit edit/save transaction path.
/// Display tab width does not participate in Python's indentation semantics.
pub fn normalize(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var unit: usize = 0;
    var quotes: Quotes = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (quotes.quote == 0 and quotes.depth == 0) {
            const p = prefix(line, 0);
            if (p.end > 0 and p.end < line.len and line[p.end] != '#' and std.mem.indexOfScalar(u8, line[0..p.end], '\t') == null) {
                unit = if (unit == 0) p.columns else std.math.gcd(unit, p.columns);
            }
        }
        quotes.feed(line);
    }
    if (unit == 0) unit = width;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len);
    lines = std.mem.splitScalar(u8, text, '\n');
    quotes = .{};
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(allocator, '\n');
        first = false;
        var start: usize = 0;
        if (quotes.quote == 0) {
            const p = prefix(line, 0);
            start = p.end;
            var spaces: usize = 0;
            for (line[0..p.end]) |ch| {
                if (ch == '\t') {
                    if (spaces != 0) {
                        try out.appendNTimes(allocator, '\t', (spaces + unit - 1) / unit);
                        spaces = 0;
                    }
                    try out.append(allocator, '\t');
                } else spaces += 1;
            }
            try out.appendNTimes(allocator, '\t', (spaces + unit - 1) / unit);
        }
        try out.appendSlice(allocator, line[start..]);
        quotes.feed(line);
    }
    return out.toOwnedSlice(allocator);
}

pub fn inLiteral(text: []const u8, cursor: usize) bool {
    var quotes: Quotes = .{};
    var lines = std.mem.splitScalar(u8, text[0..@min(cursor, text.len)], '\n');
    while (lines.next()) |line| quotes.feed(line);
    return quotes.quote != 0;
}

test "indent conversion preserves literal data and two-space nesting" {
    const source = "if x:\n  if y:\n    value = '''a\n    literal spaces\n    '''\n  done()\n";
    const actual = try normalize(std.testing.allocator, source);
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings("if x:\n\tif y:\n\t\tvalue = '''a\n    literal spaces\n    '''\n\tdone()\n", actual);
}

test "Python logical statements ignore caret prefix, comments and literal colons" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 8), columns("        return x", 2));
    try t.expectEqual(@as(usize, 4), columns("if x: # comment", 15));
    try t.expectEqual(@as(usize, 0), columns("value = 'text:'", 15));
    try t.expectEqual(@as(usize, 4), columns("value = {'key':", 14));
    try t.expectEqual(@as(usize, 4), columns("async def f():", 14));
    try t.expectEqual(@as(usize, 4), columns("def f(\n    x: int,\n) -> int:", 100));
    try t.expectEqual(@as(usize, 0), columns("value = (\n    1,\n)", 100));
    try t.expectEqual(@as(usize, 4), columns("    x = '''hello:\n    world:", 100));
}

test "blank Python lines continue the previous statement" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 4), columns("if x:\n\n", 6));
    try t.expectEqual(@as(usize, 4), columns("def f():\n    a = 1\n\n", 19));
    try t.expectEqual(@as(usize, 4), columns("value = [\n\n", 10));
    try t.expectEqual(@as(usize, 0), columns("\n", 0));
    try t.expectEqual(@as(usize, 0), columns("x = 1\n", 6));
    // Literal contents are data: a blank line inside one keeps its column.
    try t.expectEqual(@as(usize, 0), columns("value = '''\n\n'''", 12));
}
