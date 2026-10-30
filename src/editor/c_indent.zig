//! C-family newlines preserve whitespace bytes; only a real opening brace
//! adds one literal tab. An empty line carries no indentation of its own, so
//! it continues the enclosing block instead of its outer column. No dependence
//! on asynchronous syntax/LSP snapshots.
const std = @import("std");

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
pub fn openText(text: []const u8, cursor: usize, above: bool, out: []u8) []const u8 {
    if (out.len == 0) return out;
    const blank = blankLine(text, cursor);
    const own = prefix(text, cursor);
    var indent = Indent{ .start = own.start, .end = own.end };
    if (blank) {
        // An empty line has no indentation to copy: continue its enclosing
        // block instead of the (often outer) column it happens to carry.
        indent = blockIndent(text, cursor) orelse indent;
    }
    // A blank line's block tab applies on either side; only a real line's
    // unmatched opening brace indents the line opened beneath it.
    const tab = if (blank) indent.extra else !above and opensBlock(text, cursor);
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
fn blockIndent(text: []const u8, cursor: usize) ?Indent {
    const brace = openBrace(text, prefix(text, cursor).start, 0) orelse return null;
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

/// The innermost `{` opened at or after `from` and still open at `end`.
/// Comments and literals are skipped so their braces never count.
fn openBrace(text: []const u8, end: usize, from: usize) ?usize {
    var opened: [32]usize = undefined;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < end) {
        const ch = text[i];
        if (ch == '/' and i + 1 < end) {
            if (text[i + 1] == '/') {
                i = std.mem.indexOfScalarPos(u8, text, i + 2, '\n') orelse end;
                continue;
            }
            if (text[i + 1] == '*') {
                i = if (std.mem.indexOfPos(u8, text, i + 2, "*/")) |close| close + 2 else end;
                continue;
            }
        }
        if (ch == 'R' and i + 1 < end and text[i + 1] == '"') {
            // C++ raw-string delimiters contain at most sixteen bytes.
            const delimiter_start = i + 2;
            const delimiter_end = std.mem.indexOfScalarPos(u8, text, delimiter_start, '(') orelse end;
            if (delimiter_end < end and delimiter_end - delimiter_start <= 16) {
                const delimiter = text[delimiter_start..delimiter_end];
                i = delimiter_end + 1;
                while (i < end) : (i += 1) {
                    if (text[i] == ')' and std.mem.startsWith(u8, text[i + 1 ..], delimiter) and
                        i + 1 + delimiter.len < text.len and text[i + 1 + delimiter.len] == '"')
                    {
                        i += delimiter.len + 2;
                        break;
                    }
                }
                continue;
            }
        }
        if (ch == '\'' or ch == '"') {
            i += 1;
            while (i < end) {
                const quoted = text[i];
                i += 1;
                if (quoted == '\\') {
                    i = @min(i + 1, end);
                } else if (quoted == ch or quoted == '\n') break;
            }
            continue;
        }
        if (std.ascii.isAlphanumeric(ch) or ch == '_') {
            const number = std.ascii.isDigit(ch);
            i += 1;
            while (i < end and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_' or
                (number and (text[i] == '\'' or text[i] == '.')))) : (i += 1)
            {
                // Leave the R for the raw-string branch, including u8R/uR/LR.
                if (text[i] == 'R' and i + 1 < end and text[i + 1] == '"') break;
            }
            continue;
        }
        if (i >= from) {
            if (ch == '{') {
                if (depth < opened.len) opened[depth] = i;
                depth += 1;
            }
            if (ch == '}') depth -|= 1;
        }
        i += 1;
    }
    if (depth == 0 or depth > opened.len) return null;
    return opened[depth - 1];
}

fn opensBlock(text: []const u8, cursor: usize) bool {
    const start = prefix(text, cursor).start;
    const end = @min(cursor, text.len);
    if (std.mem.indexOfScalar(u8, text[start..end], '{') == null) return false;
    return openBrace(text, end, start) != null;
}

test "open lines preserve exact prefixes instead of rounding spaces to tabs" {
    var out: [257]u8 = undefined;
    try std.testing.expectEqualStrings("\n  ", openText("  call();", 9, false, &out));
    try std.testing.expectEqualStrings("\n    ", openText("    call();", 11, false, &out));
    try std.testing.expectEqualStrings("\n\t  ", openText("\t  call();", 10, false, &out));
    try std.testing.expectEqualStrings("  \n", openText("  if (ok) {", 11, true, &out));
}

test "o and Enter add one tab after a real unmatched opening brace" {
    var out: [257]u8 = undefined;
    try std.testing.expectEqualStrings("\n\t", openText("int main() {\n}", 12, false, &out));
    try std.testing.expectEqualStrings("\n\t\t", openText("\tif (ok) {", 10, false, &out));
    try std.testing.expectEqualStrings("\n    \t", openText("    if (ok) {", 13, false, &out));
    try std.testing.expectEqualStrings("\n\t", openText("if (ok) {}", 9, false, &out));
    try std.testing.expectEqualStrings("\n", openText("if (ok) {}", 10, false, &out));
    try std.testing.expectEqualStrings("\n", openText("}", 1, false, &out));
    try std.testing.expectEqualStrings("\n", openText("", 0, false, &out));
}

test "braces in C comments and C++ literals cannot add indentation" {
    var out: [257]u8 = undefined;
    for ([_][]const u8{
        "// {",          "/* { */",                           "/* comment\n{",                  "const char *s = \"{\";",
        "char c = '{';", "auto s = R\"tag({ \" {\n{ )tag\";", "auto s = u8R\"tag(\"{\")tag\";", "int values[] = {1, 2};",
    }) |text| try std.testing.expectEqualStrings("\n", openText(text, text.len, false, &out));
    for ([_][]const u8{
        "int main() { // }",             "int main() { /* } */", "/* { */ int main() {",
        "/* comment\n} */ int main() {", "if (value > 1'000) {", "if (c == u8'{') {",
        "if (s == R\"tag({)tag\") {",
    }) |text| try std.testing.expectEqualStrings("\n\t", openText(text, text.len, false, &out));
}

test "open line output stays bounded even with a long prefix" {
    var out: [1]u8 = undefined;
    try std.testing.expectEqualStrings("\n", openText("    {", 5, false, &out));
    try std.testing.expectEqualStrings("\n", openText("    {", 5, true, &out));
    try std.testing.expectEqualStrings("", openText("{", 1, false, out[0..0]));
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
    try std.testing.expectEqualStrings("\n\t", openText(tabbed, testLineEnd(tabbed, 2), false, &out));
    // Space indentation is copied from the block's own first code line.
    const spaced = "int main(void) {\n    int x = 0;\n\n    return x;\n}";
    try std.testing.expectEqualStrings("\n    ", openText(spaced, testLineEnd(spaced, 2), false, &out));
    const nested = "void f(void) {\n\tif (x) {\n\t\tg();\n\n\t\th();\n\t}\n}";
    try std.testing.expectEqualStrings("\n\t\t", openText(nested, testLineEnd(nested, 3), false, &out));
    const after_close = "void f(void) {\n\tif (x) {\n\t\tg();\n\t}\n\n\th();\n}";
    try std.testing.expectEqualStrings("\n\t", openText(after_close, testLineEnd(after_close, 4), false, &out));
    const before_close = "int main(void) {\n\tint x;\n\n}";
    try std.testing.expectEqualStrings("\n\t", openText(before_close, testLineEnd(before_close, 2), false, &out));
    const empty = "int main(void) {\n\n}";
    try std.testing.expectEqualStrings("\n\t", openText(empty, testLineEnd(empty, 1), false, &out));
    try std.testing.expectEqualStrings("\t\n", openText(empty, testLineEnd(empty, 1), true, &out));
    // A multi-line statement above the empty line must not bias it deeper.
    const continuation = "int main(void) {\n\tfoo(bar,\n\t\tbaz);\n\n\treturn 0;\n}";
    try std.testing.expectEqualStrings("\n\t", openText(continuation, testLineEnd(continuation, 3), false, &out));
    const comment = "int main(void) {\n\t/* { */\n\n\treturn 0;\n}";
    try std.testing.expectEqualStrings("\n\t", openText(comment, testLineEnd(comment, 2), false, &out));
    // Outside any block the blank line keeps its own whitespace.
    const top = "int x;\n  \n";
    try std.testing.expectEqualStrings("\n  ", openText(top, testLineEnd(top, 1), false, &out));
}
