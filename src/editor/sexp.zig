//! S-expression form and symbol extraction over a byte buffer.
//!
//! Pure helpers, unit-tested; the runner copies the document before scanning
//! (a scheme evaluation is user-triggered, never frame-path work). The
//! scanner implements the Scheme reader's lexical rules that matter for
//! bracket balance: line comments, nested `#| |#` block comments, datum
//! comments (`#;`), string literals with escapes, character literals
//! (`#\(` must not open a form), quote/quasiquote sugar, and vectors.
const std = @import("std");

pub const FormRange = struct { start: usize, end: usize };

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
}

fn isDelimiter(c: u8) bool {
    return isWhitespace(c) or c == '(' or c == ')' or c == '[' or c == ']' or
        c == '"' or c == ';';
}

/// Skips whitespace and comments from `i`. Returns the new index. A datum
/// comment (`#;`) is NOT consumed here (it needs the datum skipper).
fn skipInsignificant(buf: []const u8, start: usize) usize {
    var i = start;
    while (i < buf.len) {
        const c = buf[i];
        if (isWhitespace(c)) {
            i += 1;
        } else if (c == ';') {
            while (i < buf.len and buf[i] != '\n') i += 1;
        } else if (c == '#' and i + 1 < buf.len and buf[i + 1] == '|') {
            i += 2;
            var depth: usize = 1;
            while (i < buf.len and depth > 0) {
                if (i + 1 < buf.len and buf[i] == '#' and buf[i + 1] == '|') {
                    depth += 1;
                    i += 2;
                } else if (i + 1 < buf.len and buf[i] == '|' and buf[i + 1] == '#') {
                    depth -= 1;
                    i += 2;
                } else i += 1;
            }
        } else return i;
    }
    return i;
}

/// Skips one datum starting at `i` (which must sit on the datum's first
/// character). Returns the exclusive end offset.
pub fn skipDatum(buf: []const u8, start: usize) usize {
    var i = start;
    while (true) {
        i = skipInsignificant(buf, i);
        if (i >= buf.len) return i;
        switch (buf[i]) {
            '(', '[' => return skipList(buf, i),
            ')' => return i, // unbalanced: treat as end
            ']' => return i,
            '"' => return skipString(buf, i),
            '\'' => {
                i += 1;
                continue;
            }, // quote sugar prefixes the next datum
            '`' => {
                i += 1;
                continue;
            },
            ',' => {
                i += if (i + 1 < buf.len and buf[i + 1] == '@') 2 else 1;
                continue;
            },
            '#' => {
                if (i + 1 < buf.len and (buf[i + 1] == '(' or buf[i + 1] == '[')) return skipList(buf, i + 1);
                if (i + 1 < buf.len and buf[i + 1] == ';') {
                    _ = skipDatum(buf, i + 2); // datum comment: skip the next datum
                    i += 2;
                    continue;
                }
                if (i + 1 < buf.len and buf[i + 1] == '\\') {
                    // Character datum: consume `#\` plus one literal char or
                    // a name up to a delimiter (`#\(`, `#\space`).
                    var j = i + 2;
                    if (j < buf.len) j += 1;
                    while (j < buf.len and !isDelimiter(buf[j])) j += 1;
                    return j;
                }
                return skipAtom(buf, i);
            },
            else => return skipAtom(buf, i),
        }
    }
}

fn skipString(buf: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < buf.len) {
        if (buf[i] == '\\') {
            i += 2;
        } else if (buf[i] == '"') {
            return i + 1;
        } else i += 1;
    }
    return buf.len;
}

fn skipList(buf: []const u8, open: usize) usize {
    var i = open + 1;
    var depth: usize = 1;
    while (i < buf.len) {
        i = skipInsignificant(buf, i);
        if (i >= buf.len) return buf.len;
        const c = buf[i];
        if (c == '(' or c == '[') {
            depth += 1;
            i += 1;
        } else if (c == ')' or c == ']') {
            depth -= 1;
            i += 1;
            if (depth == 0) return i;
        } else if (c == '"') {
            i = skipString(buf, i);
        } else if (c == '#' and i + 1 < buf.len and buf[i + 1] == '\\') {
            // Character datum inside a list: skip its two-or-more bytes.
            var j = i + 2;
            if (j < buf.len) j += 1;
            while (j < buf.len and !isDelimiter(buf[j])) j += 1;
            i = j;
        } else if (c == '#' and i + 1 < buf.len and buf[i + 1] == ';') {
            i = skipDatum(buf, i + 2);
        } else {
            // One atom.
            const atom_end = skipAtom(buf, i);
            if (atom_end == i) return buf.len; // safety: no progress
            i = atom_end;
        }
    }
    return buf.len;
}

fn skipAtom(buf: []const u8, start: usize) usize {
    var i = start;
    while (i < buf.len and !isDelimiter(buf[i])) i += 1;
    return i;
}

/// Returns the byte range of the form the cursor belongs to: the top-level
/// datum containing the cursor, or the last completed datum when the cursor
/// sits at its end or in the whitespace after it. Null when the cursor is
/// inside no form (leading whitespace/comments, or a comment gap between
/// datums).
pub fn formRangeAt(buf: []const u8, cursor: usize) ?FormRange {
    const limit = @min(cursor, buf.len);
    var i: usize = 0;
    var current: ?FormRange = null;
    while (true) {
        i = skipInsignificant(buf, i);
        if (i >= buf.len) break;
        const start = i;
        const end = skipDatum(buf, start);
        if (end <= start) break;
        if (start > limit) {
            // The cursor lies before this datum: keep the previous form when
            // the cursor is directly at its end (eval at the closing paren).
            if (current) |prev| {
                if (limit >= prev.start) return prev;
            }
            return null;
        }
        current = .{ .start = start, .end = end };
        if (limit < end) return current;
        if (end == limit) return current;
        i = end;
    }
    return current;
}

/// Returns the range of the symbol token around the cursor, or null. Quote
/// sugar (`'foo`) is included when attached, and callers strip it.
pub fn symbolRangeAt(buf: []const u8, cursor: usize) ?FormRange {
    const at = @min(cursor, buf.len);
    var start = at;
    while (start > 0 and !isDelimiter(buf[start - 1]) and buf[start - 1] != '\'' and
        buf[start - 1] != '`') start -= 1;
    var end = at;
    while (end < buf.len and !isDelimiter(buf[end]) and buf[end] != '\'' and
        buf[end] != '`') end += 1;
    if (start == end) return null;
    return .{ .start = start, .end = end };
}

test "formRangeAt finds the enclosing top-level form" {
    const buf = "(define (f x) (+ x 1))\n(define g 2)";
    const a = formRangeAt(buf, 8).?;
    try std.testing.expectEqualStrings("(define (f x) (+ x 1))", buf[a.start..a.end]);
    const b = formRangeAt(buf, buf.len).?;
    try std.testing.expectEqualStrings("(define g 2)", buf[b.start..b.end]);
}

test "formRangeAt ignores parens in strings, comments, and char literals" {
    const buf = "(display #\\( \";not a form\" #| ) |# end)\n; ) stray\n(+ 1 2)";
    const a = formRangeAt(buf, 5).?;
    try std.testing.expectEqualStrings("(display #\\( \";not a form\" #| ) |# end)", buf[a.start..a.end]);
    const b = formRangeAt(buf, buf.len).?;
    try std.testing.expectEqualStrings("(+ 1 2)", buf[b.start..b.end]);
}

test "formRangeAt handles quote sugar and datum comments" {
    const buf = "'(1 2 3) #;(ignored (also)) '(a b)";
    const a = formRangeAt(buf, 2).?;
    try std.testing.expectEqualStrings("'(1 2 3)", buf[a.start..a.end]);
    const b = formRangeAt(buf, buf.len).?;
    try std.testing.expectEqualStrings("'(a b)", buf[b.start..b.end]);
}

test "formRangeAt returns null before the first form" {
    try std.testing.expect(formRangeAt("  ; hi\n(+ 1 2)", 1) == null);
}

test "symbolRangeAt takes the token under the cursor" {
    const buf = "(map add1 '(1 2))";
    const a = symbolRangeAt(buf, 6).?;
    try std.testing.expectEqualStrings("add1", buf[a.start..a.end]);
    try std.testing.expect(symbolRangeAt(buf, 0) == null);
}
