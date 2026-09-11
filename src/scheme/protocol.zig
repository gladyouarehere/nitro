//! One-line s-expression protocol between the editor and the Chez swank
//! child (src/scheme/nitro-swank.scm).
//!
//! Every request and reply is a single line holding exactly one datum; the
//! writer escapes strings so requests never span lines (the child's `read`
//! accepts the escaped form unchanged), and replies are line-framed by the
//! server's `newline`.
const std = @import("std");

/// Appends `(op <id> "<arg>")` with the argument escaped for the Scheme
/// reader. `arg` may be empty (ping).
pub fn writeRequest(writer: anytype, op: []const u8, id: i64, arg: []const u8) !void {
    try writer.writeByte('(');
    try writer.writeAll(op);
    try writer.print(" {d}", .{id});
    if (arg.len > 0) {
        try writer.writeAll(" \"");
        try writeEscaped(writer, arg);
        try writer.writeByte('"');
    }
    try writer.writeAll(")\n");
}

fn writeEscaped(writer: anytype, bytes: []const u8) !void {
    for (bytes) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => try writer.writeByte(c),
        }
    }
}

pub const ReplyKind = enum { pong, ok, err };

pub const Reply = struct {
    kind: ReplyKind,
    id: i64,
    /// `value`/`output` borrow the caller's buffer.
    value: []const u8 = "",
    output: []const u8 = "",
};

/// Parses one reply line (no trailing newline). Returns null when the line
/// is empty/whitespace, and error.MalformedReply for anything the fixed reply
/// shapes do not produce.
pub fn parseReply(line: []const u8) !?Reply {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0) return null;
    if (trimmed[0] != '(') return error.MalformedReply;
    var i: usize = 1;
    const kind_start = i;
    while (i < trimmed.len and trimmed[i] != ' ' and trimmed[i] != ')') i += 1;
    const kind_name = trimmed[kind_start..i];
    i = skipSpaces(trimmed, i);
    const id = parseId(trimmed, &i) catch return error.MalformedReply;
    var reply = Reply{ .kind = undefined, .id = id };
    if (std.mem.eql(u8, kind_name, "pong")) {
        reply.kind = .pong;
    } else if (std.mem.eql(u8, kind_name, "ok")) {
        reply.kind = .ok;
        i = skipSpaces(trimmed, i);
        reply.value = try parseString(trimmed, &i);
        i = skipSpaces(trimmed, i);
        reply.output = try parseString(trimmed, &i);
    } else if (std.mem.eql(u8, kind_name, "error")) {
        reply.kind = .err;
        i = skipSpaces(trimmed, i);
        reply.value = try parseString(trimmed, &i);
    } else return error.MalformedReply;
    return reply;
}

fn skipSpaces(buf: []const u8, start: usize) usize {
    var i = start;
    while (i < buf.len and (buf[i] == ' ' or buf[i] == '\t')) i += 1;
    return i;
}

fn parseId(buf: []const u8, i: *usize) !i64 {
    const start = i.*;
    if (start < buf.len and (buf[start] == '-' or buf[start] == '+')) i.* += 1;
    while (i.* < buf.len and buf[i.*] >= '0' and buf[i.*] <= '9') i.* += 1;
    if (i.* == start) return error.MalformedReply;
    return std.fmt.parseInt(i64, buf[start..i.*], 10) catch error.MalformedReply;
}

fn parseString(buf: []const u8, i: *usize) ![]const u8 {
    if (i.* >= buf.len or buf[i.*] != '"') return error.MalformedReply;
    i.* += 1;
    const start = i.*;
    while (i.* < buf.len) {
        switch (buf[i.*]) {
            '\\' => i.* += 2,
            '"' => {
                const end = i.*;
                i.* += 1;
                return buf[start..end];
            },
            else => i.* += 1,
        }
    }
    return error.MalformedReply;
}

test "writeRequest escapes and frames one line" {
    var buf: [256]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try writeRequest(&fbs, "eval", 7, "(display \"hi\")\n(+ 1 2)");
    try std.testing.expectEqualStrings(
        "(eval 7 \"(display \\\"hi\\\")\\n(+ 1 2)\")\n",
        fbs.buffered(),
    );
}

/// Unescapes `escaped` (the raw bytes between the quotes) into `out`.
/// Returns the produced length.
pub fn unescape(escaped: []const u8, out: []u8) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < escaped.len) {
        if (escaped[i] == '\\' and i + 1 < escaped.len) {
            const c = escaped[i + 1];
            const decoded: u8 = switch (c) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => c,
            };
            out[n] = decoded;
            i += 2;
        } else {
            out[n] = escaped[i];
            i += 1;
        }
        n += 1;
        if (n == out.len) break;
    }
    return n;
}

test "parseReply handles every server shape" {
    const pong = (try parseReply("(pong 3)")).?;
    try std.testing.expectEqual(ReplyKind.pong, pong.kind);
    try std.testing.expectEqual(@as(i64, 3), pong.id);

    const ok = (try parseReply("(ok 4 \"(+ 1 2)\" \"printed\")")).?;
    try std.testing.expectEqual(ReplyKind.ok, ok.kind);
    var unesc: [64]u8 = undefined;
    const value_len = unescape(ok.value, &unesc);
    try std.testing.expectEqualStrings("(+ 1 2)", unesc[0..value_len]);
    const output_len = unescape(ok.output, &unesc);
    try std.testing.expectEqualStrings("printed", unesc[0..output_len]);

    const err = (try parseReply("(error 5 \"bad form\")")).?;
    try std.testing.expectEqual(ReplyKind.err, err.kind);
    try std.testing.expectEqualStrings("bad form", err.value[0..unescape(err.value, &unesc)]);

    try std.testing.expect((try parseReply("   ")) == null);
    try std.testing.expectError(error.MalformedReply, parseReply("(what 6)"));
}
