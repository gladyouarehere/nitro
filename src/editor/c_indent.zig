//! C-family newlines preserve whitespace bytes; only a real opening brace
//! adds one literal tab. No dependence on asynchronous syntax/LSP snapshots.
const std = @import("std");

pub fn prefix(text: []const u8, cursor: usize) struct { start: usize, end: usize } {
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
    const leading = prefix(text, cursor);
    const count = @min(leading.end - leading.start, out.len - 1);
    const extra: usize = if (!above and opensBlock(text, cursor) and count < out.len - 1) 1 else 0;
    const offset: usize = if (above) 0 else 1;
    @memcpy(out[offset..][0..count], text[leading.start..][0..count]);
    if (extra != 0) out[offset + count] = '\t';
    out[if (above) count else 0] = '\n';
    return out[0 .. 1 + count + extra];
}

fn opensBlock(text: []const u8, cursor: usize) bool {
    const start = prefix(text, cursor).start;
    const end = @min(cursor, text.len);
    if (std.mem.indexOfScalar(u8, text[start..end], '{') == null) return false;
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
        if (i >= start) {
            if (ch == '{') depth += 1;
            if (ch == '}') depth -|= 1;
        }
        i += 1;
    }
    return depth != 0;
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
