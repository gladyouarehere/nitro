//! Lexical indentation for source delimiters, independent of LSP and highlighting.
const std = @import("std");

pub const Dialect = enum {
    cpp,
    zig,
    rust,
    go,
    javascript,
    json,
    css,
    scss,
    lua,
    clojure,
    python,

    pub fn fromLanguage(name: []const u8) ?Dialect {
        return languages.get(name);
    }

    const languages = std.StaticStringMap(Dialect).initComptime(.{
        .{ "c", .cpp },                 .{ "cpp", .cpp },                    .{ "zig", .zig },               .{ "rust", .rust },                  .{ "go", .go },
        .{ "javascript", .javascript }, .{ "javascriptreact", .javascript }, .{ "typescript", .javascript }, .{ "typescriptreact", .javascript }, .{ "json", .json },
        .{ "jsonc", .json },            .{ "css", .css },                    .{ "scss", .scss },             .{ "less", .scss },                  .{ "lua", .lua },
        .{ "clojure", .clojure },       .{ "python", .python },
    });

    fn slashLineComment(self: Dialect) bool {
        return switch (self) {
            .cpp, .zig, .rust, .go, .javascript, .json, .scss => true,
            else => false,
        };
    }

    fn slashBlockComment(self: Dialect) bool {
        return switch (self) {
            .cpp, .rust, .go, .javascript, .json, .css, .scss => true,
            else => false,
        };
    }
};

pub const Prefix = struct { start: usize, end: usize };

pub fn prefix(text: []const u8, cursor: usize) Prefix {
    var start = @min(cursor, text.len);
    while (start > 0 and text[start - 1] != '\n') start -= 1;
    var end = start;
    while (end < text.len and (text[end] == ' ' or text[end] == '\t')) end += 1;
    return .{ .start = start, .end = end };
}

/// `cursor` is the split point for Enter or the current line's end for o/O.
/// Preserve spaces used for alignment, rather than rounding them to tab stops.
pub fn openText(dialect: Dialect, text: []const u8, cursor: usize, above: bool, out: []u8) []const u8 {
    if (out.len == 0) return out;
    const blank = blankLine(text, cursor);
    const own = prefix(text, cursor);
    var indent = Indent{ .start = own.start, .end = own.end };
    if (blank) {
        // An empty line has no indentation to copy: continue its enclosing
        // block instead of the (often outer) column it happens to carry.
        indent = blockIndent(dialect, text, cursor) orelse indent;
    }
    // A blank line's block tab applies on either side; only a real line's
    // unmatched opening brace indents the line opened beneath it.
    const tab = if (blank) indent.extra else !above and opensBlock(dialect, text, cursor);
    const count = @min(indent.end - indent.start, out.len - 1);
    const extra: usize = if (tab and count < out.len - 1) 1 else 0;
    const offset: usize = if (above) 0 else 1;
    @memcpy(out[offset..][0..count], text[indent.start..][0..count]);
    if (extra != 0) out[offset + count] = '\t';
    out[if (above) count + extra else 0] = '\n';
    return out[0 .. 1 + count + extra];
}

const Indent = struct { start: usize, end: usize, extra: bool = false };

/// A whitespace-only line: its own column is not indentation the user chose.
fn blankLine(text: []const u8, cursor: usize) bool {
    const start = prefix(text, cursor).start;
    return blankSlice(text[start .. std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len]);
}

fn blankSlice(line: []const u8) bool {
    for (line) |ch| if (ch != ' ' and ch != '\t' and ch != '\r') return false;
    return true;
}

/// Indentation a blank line continues: the enclosing block's first code line,
/// copied byte for byte so tab- and space-indented files keep their own style.
fn blockIndent(dialect: Dialect, text: []const u8, cursor: usize) ?Indent {
    const brace = matchingOpen(dialect, text[0..prefix(text, cursor).start], 0, '}') orelse return null;
    const brace_prefix = prefix(text, brace);
    const fallback = Indent{ .start = brace_prefix.start, .end = brace_prefix.end, .extra = true };
    var line = (std.mem.indexOfScalarPos(u8, text, brace, '\n') orelse return fallback) + 1;
    while (line < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, line, '\n') orelse text.len;
        const lead = prefix(text, line);
        if (!blankSlice(text[lead.end..end])) {
            if (lead.end - lead.start > brace_prefix.end - brace_prefix.start)
                return .{ .start = lead.start, .end = lead.end };
            break; // an empty block: the next line is already its closing brace
        }
        line = end + 1;
    }
    return fallback;
}

/// Match a leading closer against source before the caret. Preserve the
/// exact whitespace bytes of the opener's line, including alignment spaces.
pub fn closingPrefix(dialect: Dialect, text: []const u8, cursor: usize, closer: u8) ?[]const u8 {
    if (closer != '}' and (dialect != .python or (closer != ')' and closer != ']'))) return null;
    const leading = prefix(text, cursor);
    if (cursor > leading.end) return null;
    const open = matchingOpen(dialect, text[0..cursor], 0, closer) orelse return null;
    const target = prefix(text, open);
    return text[target.start..target.end];
}

fn opener(closer: u8) u8 {
    return switch (closer) {
        ')' => '(',
        ']' => '[',
        '}' => '{',
        else => unreachable,
    };
}

/// Walk only the available source prefix. An unfinished comment or multiline
/// literal consumes the caret, so typing a delimiter there is a literal edit.
fn matchingOpen(dialect: Dialect, text: []const u8, from: usize, closer: u8) ?usize {
    const scan = scanDelimiters(dialect, text, from, .source) orelse return null;
    const at = scan.last_open orelse return null;
    return if (text[at] == opener(closer)) at else null;
}

pub fn insideCBlock(text: []const u8) bool {
    return matchingOpen(.cpp, text, 0, '}') != null;
}

/// A replacement inside a C-family block owns its own braces. Includes
/// belong in the file prelude and are checked separately.
pub fn isCBlockFragment(text: []const u8) bool {
    return isCFragment(text, .body);
}

pub fn isCFileFragment(text: []const u8) bool {
    return isCFragment(text, .file);
}

fn isCFragment(text: []const u8, mode: ScanMode) bool {
    if (std.mem.endsWith(u8, std.mem.trimEnd(u8, text, " \t\r\n"), "\\")) return false;
    const scan = scanDelimiters(.cpp, text, 0, mode) orelse return false;
    return scan.last_open == null;
}

const ScanMode = enum { source, file, body };
const DelimiterScan = struct { last_open: ?usize };

fn scanDelimiters(dialect: Dialect, text: []const u8, from: usize, mode: ScanMode) ?DelimiterScan {
    var opened: [128]usize = undefined;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        const tail = text[i..];
        if ((dialect.slashLineComment() and std.mem.startsWith(u8, tail, "//")) or
            (dialect == .python and ch == '#') or (dialect == .clojure and ch == ';') or
            (dialect == .zig and std.mem.startsWith(u8, tail, "\\\\")))
        {
            i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse break;
            i += 1;
            continue;
        }
        if (dialect.slashBlockComment() and std.mem.startsWith(u8, tail, "/*")) {
            i = blockCommentEnd(text, i + 2, dialect == .rust) orelse return null;
            continue;
        }
        if (dialect == .lua) {
            const comment = std.mem.startsWith(u8, tail, "--");
            const at = i + if (comment) @as(usize, 2) else 0;
            if (luaLongStart(text[at..])) |equals| {
                i = rawEnd(text, at + equals + 2, ']', '=', equals, ']') orelse return null;
                continue;
            }
            if (comment) {
                i = (std.mem.indexOfScalarPos(u8, text, at, '\n') orelse break) + 1;
                continue;
            }
        }
        if (dialect == .cpp and ch == 'R' and std.mem.startsWith(u8, tail[1..], "\"")) {
            const delimiter_start = i + 2;
            if (std.mem.indexOfScalarPos(u8, text, delimiter_start, '(')) |start| {
                if (start - delimiter_start <= 16) {
                    const delimiter = text[delimiter_start..start];
                    i = start + 1;
                    while (std.mem.indexOfScalarPos(u8, text, i, ')')) |candidate| {
                        i = candidate + 1;
                        const after = i + delimiter.len;
                        if (after < text.len and text[after] == '"' and std.mem.startsWith(u8, text[i..], delimiter)) {
                            i = after + 1;
                            break;
                        }
                    } else return null;
                    continue;
                }
            }
        }
        if (dialect == .rust) {
            const raw_at = i + @as(usize, @intFromBool(ch == 'b' or ch == 'c'));
            if (raw_at < text.len and text[raw_at] == 'r') {
                var quote = raw_at + 1;
                while (quote < text.len and text[quote] == '#') quote += 1;
                if (quote < text.len and text[quote] == '"') {
                    i = rawEnd(text, quote + 1, '"', '#', quote - raw_at - 1, null) orelse return null;
                    continue;
                }
            }
            if (ch == '\'' and tail.len > 2 and (std.ascii.isAlphabetic(tail[1]) or tail[1] == '_') and tail[2] != '\'') {
                i += 1; // Rust lifetime or label.
                continue;
            }
        }
        if (dialect == .clojure and ch == '\\') {
            i = @min(i + 2, text.len); // Character literal, including \}.
            continue;
        }
        if (ch == '"' or (ch == '\'' and dialect != .clojure) or
            (ch == '`' and (dialect == .javascript or dialect == .go)))
        {
            const triple = dialect == .python and tail.len >= 3 and tail[1] == ch and tail[2] == ch;
            i = quotedEnd(text, i, triple, !(dialect == .go and ch == '`'), dialect != .rust) orelse return null;
            continue;
        }
        if (std.ascii.isAlphanumeric(ch) or ch == '_') {
            const start = i;
            const c_number = dialect == .cpp and std.ascii.isDigit(ch);
            i += 1;
            while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_' or
                (c_number and (text[i] == '\'' or text[i] == '.')))) : (i += 1)
            {
                // Leave the R for a C++ raw string, including u8R/uR/LR.
                if (dialect == .cpp and text[i] == 'R' and i + 1 < text.len and text[i + 1] == '"') break;
            }
            if (mode == .body and std.mem.eql(u8, text[start..i], "extern")) return null;
            continue;
        }
        if (i >= from) {
            if ((mode == .body and ch == '#') or (mode != .source and ch == '`')) return null;
            const all_delimiters = dialect == .python;
            if (ch == '{' or (all_delimiters and (ch == '(' or ch == '['))) {
                if (depth < opened.len) opened[depth] = i;
                depth += 1;
            } else if (ch == '}' or (all_delimiters and (ch == ')' or ch == ']'))) {
                if (mode != .source and depth == 0) return null;
                if (depth <= opened.len and depth != 0 and text[opened[depth - 1]] != opener(ch)) return null;
                depth -|= 1;
            }
        }
        i += 1;
    }
    if (depth > opened.len) return null;
    return .{ .last_open = if (depth == 0) null else opened[depth - 1] };
}

fn quotedEnd(text: []const u8, start: usize, triple: bool, escapes: bool, single_line: bool) ?usize {
    const quote = text[start];
    const width: usize = if (triple) 3 else 1;
    var i = start + width;
    while (i < text.len) {
        const ch = text[i];
        if (escapes and ch == '\\') {
            i += 2;
        } else if (ch == quote and (width == 1 or (i + 2 < text.len and text[i + 1] == quote and text[i + 2] == quote))) {
            return i + width;
        } else if (ch == '\n' and single_line and !triple and quote != '`') {
            return i + 1;
        } else i += 1;
    }
    return null;
}

fn blockCommentEnd(text: []const u8, at: usize, nested: bool) ?usize {
    if (!nested) return if (std.mem.indexOfPos(u8, text, at, "*/")) |close| close + 2 else null;
    var depth: usize = 1;
    var i = at;
    while (i + 1 < text.len) {
        if (std.mem.startsWith(u8, text[i..], "/*")) {
            depth += 1;
            i += 2;
        } else if (std.mem.startsWith(u8, text[i..], "*/")) {
            depth -= 1;
            i += 2;
            if (depth == 0) return i;
        } else i += 1;
    }
    return null;
}

fn luaLongStart(text: []const u8) ?usize {
    if (text.len < 2 or text[0] != '[') return null;
    var i: usize = 1;
    while (i < text.len and text[i] == '=') i += 1;
    return if (i < text.len and text[i] == '[') i - 1 else null;
}

fn rawEnd(text: []const u8, at: usize, marker: u8, fill: u8, count: usize, last: ?u8) ?usize {
    var i = at;
    while (std.mem.indexOfScalarPos(u8, text, i, marker)) |candidate| {
        i = candidate + 1;
        const end = i + count;
        if (end > text.len or !std.mem.allEqual(u8, text[i..end], fill)) continue;
        if (last) |ch| {
            if (end < text.len and text[end] == ch) return end + 1;
        } else return end;
    }
    return null;
}

fn opensBlock(dialect: Dialect, text: []const u8, cursor: usize) bool {
    const start = prefix(text, cursor).start;
    const end = @min(cursor, text.len);
    if (std.mem.indexOfScalar(u8, text[start..end], '{') == null) return false;
    return matchingOpen(dialect, text[0..end], start, '}') != null;
}

test "open lines preserve exact prefixes instead of rounding spaces to tabs" {
    var out: [257]u8 = undefined;
    try std.testing.expectEqualStrings("\n  ", openText(.cpp, "  call();", 9, false, &out));
    try std.testing.expectEqualStrings("\n    ", openText(.cpp, "    call();", 11, false, &out));
    try std.testing.expectEqualStrings("\n\t  ", openText(.cpp, "\t  call();", 10, false, &out));
    try std.testing.expectEqualStrings("  \n", openText(.cpp, "  if (ok) {", 11, true, &out));
}

test "o and Enter add one tab after a real unmatched opening brace" {
    var out: [257]u8 = undefined;
    try std.testing.expectEqualStrings("\n\t", openText(.cpp, "int main() {\n}", 12, false, &out));
    try std.testing.expectEqualStrings("\n\t\t", openText(.cpp, "\tif (ok) {", 10, false, &out));
    try std.testing.expectEqualStrings("\n    \t", openText(.cpp, "    if (ok) {", 13, false, &out));
    try std.testing.expectEqualStrings("\n\t", openText(.cpp, "if (ok) {}", 9, false, &out));
    try std.testing.expectEqualStrings("\n", openText(.cpp, "if (ok) {}", 10, false, &out));
    try std.testing.expectEqualStrings("\n", openText(.cpp, "}", 1, false, &out));
    try std.testing.expectEqualStrings("\n", openText(.cpp, "", 0, false, &out));
}

test "braces in C comments and C++ literals cannot add indentation" {
    var out: [257]u8 = undefined;
    for ([_][]const u8{
        "// {",          "/* { */",                           "/* comment\n{",                  "const char *s = \"{\";",
        "char c = '{';", "auto s = R\"tag({ \" {\n{ )tag\";", "auto s = u8R\"tag(\"{\")tag\";", "int values[] = {1, 2};",
    }) |text| try std.testing.expectEqualStrings("\n", openText(.cpp, text, text.len, false, &out));
    for ([_][]const u8{
        "int main() { // }",             "int main() { /* } */", "/* { */ int main() {",
        "/* comment\n} */ int main() {", "if (value > 1'000) {", "if (c == u8'{') {",
        "if (s == R\"tag({)tag\") {",
    }) |text| try std.testing.expectEqualStrings("\n\t", openText(.cpp, text, text.len, false, &out));
}

test "leading delimiters align with the innermost matching opener across languages" {
    const cases = [_]struct { Dialect, []const u8, u8, []const u8 }{
        .{ .cpp, "int main() {\n\t", '}', "" },
        .{ .cpp, "int main() {\n  if (ok) {\n\t// }\n\t\t", '}', "  " },
        .{ .zig, "fn f() void {\n  const s =\n    \\\\ }\n  ;\n\t", '}', "" },
        .{ .rust, "fn f(x: &'a str) {\n  let s = r#\" } \" \"#;\n  /* /* } */ } */\n  ", '}', "" },
        .{ .go, "func f() {\n  s := `\n}`\n  ", '}', "" },
        .{ .javascript, "function f() {\n  const s = ` } `;\n  ", '}', "" },
        .{ .json, "{\n  \"data\": {\n    \"item\": \"}\"\n    ", '}', "  " },
        .{ .css, "a {\n  /* } */\n  ", '}', "" },
        .{ .lua, "local t = {\n  --[=[ } ]=]\n  [=[ } ]=],\n  ", '}', "" },
        .{ .clojure, "{:close \\} ; }\n  ", '}', "" },
        .{ .python, "def f():\n    return {\n        # }\n        ", '}', "    " },
        .{ .python, "data = [\n    make(\n        ", ')', "    " },
        .{ .python, "data = [\n    (1),\n    ", ']', "" },
    };
    for (cases) |case| {
        const dialect, const source, const closer, const indent = case;
        try std.testing.expectEqualStrings(indent, closingPrefix(dialect, source, source.len, closer).?);
    }
}

test "closing delimiters in literals, comments or code columns stay literal" {
    const cases = [_]struct { Dialect, []const u8, u8 }{
        .{ .cpp, "void f() {\n  /*\n    ", '}' },
        .{ .cpp, "void f() {\n  auto s = R\"raw(\n    ", '}' },
        .{ .go, "func f() {\n  s := `\n    ", '}' },
        .{ .python, "data = {\n    's': '''literal\n      ", '}' },
        .{ .python, "data = [({\n    ", ')' },
        .{ .cpp, "void f() {\n  call(); ", '}' },
        .{ .cpp, "  ", '}' },
    };
    for (cases) |case| {
        const dialect, const source, const closer = case;
        try std.testing.expect(closingPrefix(dialect, source, source.len, closer) == null);
    }
}

test "open line output stays bounded even with a long prefix" {
    var out: [1]u8 = undefined;
    try std.testing.expectEqualStrings("\n", openText(.cpp, "    {", 5, false, &out));
    try std.testing.expectEqualStrings("\n", openText(.cpp, "    {", 5, true, &out));
    try std.testing.expectEqualStrings("", openText(.cpp, "{", 1, false, out[0..0]));
}

fn testLineEnd(text: []const u8, line_index: usize) usize {
    var offset: usize = 0;
    var index: usize = 0;
    while (index < line_index) : (index += 1) {
        offset = (std.mem.indexOfScalarPos(u8, text, offset, '\n') orelse text.len) + 1;
    }
    return std.mem.indexOfScalarPos(u8, text, offset, '\n') orelse text.len;
}

test "blank lines continue the enclosing block instead of their own column" {
    var out: [257]u8 = undefined;
    const tabbed = "int main(void) {\n\tint x = 0;\n\n\treturn x;\n}";
    try std.testing.expectEqualStrings("\n\t", openText(.cpp, tabbed, testLineEnd(tabbed, 2), false, &out));
    // Space indentation is copied from the block's own first code line.
    const spaced = "int main(void) {\n    int x = 0;\n\n    return x;\n}";
    try std.testing.expectEqualStrings("\n    ", openText(.cpp, spaced, testLineEnd(spaced, 2), false, &out));
    const nested = "void f(void) {\n\tif (x) {\n\t\tg();\n\n\t\th();\n\t}\n}";
    try std.testing.expectEqualStrings("\n\t\t", openText(.cpp, nested, testLineEnd(nested, 3), false, &out));
    const after_close = "void f(void) {\n\tif (x) {\n\t\tg();\n\t}\n\n\th();\n}";
    try std.testing.expectEqualStrings("\n\t", openText(.cpp, after_close, testLineEnd(after_close, 4), false, &out));
    const before_close = "int main(void) {\n\tint x;\n\n}";
    try std.testing.expectEqualStrings("\n\t", openText(.cpp, before_close, testLineEnd(before_close, 2), false, &out));
    const empty = "int main(void) {\n\n}";
    try std.testing.expectEqualStrings("\n\t", openText(.cpp, empty, testLineEnd(empty, 1), false, &out));
    try std.testing.expectEqualStrings("\t\n", openText(.cpp, empty, testLineEnd(empty, 1), true, &out));
    // A multi-line statement above the empty line must not bias it deeper.
    const continuation = "int main(void) {\n\tfoo(bar,\n\t\tbaz);\n\n\treturn 0;\n}";
    try std.testing.expectEqualStrings("\n\t", openText(.cpp, continuation, testLineEnd(continuation, 3), false, &out));
    const comment = "int main(void) {\n\t/* { */\n\n\treturn 0;\n}";
    try std.testing.expectEqualStrings("\n\t", openText(.cpp, comment, testLineEnd(comment, 2), false, &out));
    // Outside any block the blank line keeps its own whitespace.
    const top = "int x;\n  \n";
    try std.testing.expectEqualStrings("\n  ", openText(.cpp, top, testLineEnd(top, 1), false, &out));
}
