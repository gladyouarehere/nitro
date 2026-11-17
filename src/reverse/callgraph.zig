//! reverse/callgraph — whole-image direct call graph from `objdump -d`.
//!
//! One worker-side pass over the disassembly turns every direct `call`/`bl`,
//! every tail `jmp`/`b` to another function's entry, and every GOT-indirect
//! import call (`call *[rip+x]  # <puts@GLIBC_2.2.5>`) into an edge. Nodes are
//! the analysed binary's functions (in `Project.app_symbols` order) followed
//! by imported targets, so callers of `printf` are known even though libc
//! itself is never disassembled. Indirect calls through registers or vtables
//! carry no static target and are left out.
const std = @import("std");
const model = @import("model.zig");

/// Function extent handed to the worker; index = `Project.app_symbols` index.
pub const Span = struct { address: u64, size: u64 };

pub const max_edges: usize = 8_000_000;
pub const max_externals: usize = 100_000;

pub const CallGraph = struct {
    /// Nodes `[0, function_count)` are the span list; the rest are imports
    /// named by `externals[node - function_count]`.
    function_count: usize = 0,
    externals: [][]u8 = &.{},
    /// Compressed adjacency, both directions. `*_site` is the first call
    /// instruction address of each edge (the caller-side location).
    out_start: []u32 = &.{},
    out: []u32 = &.{},
    out_site: []u64 = &.{},
    in_start: []u32 = &.{},
    in: []u32 = &.{},
    in_site: []u64 = &.{},
    /// True when a bound stopped the pass early; the graph is then partial.
    truncated: bool = false,

    pub fn deinit(self: *CallGraph, allocator: std.mem.Allocator) void {
        for (self.externals) |name| allocator.free(name);
        allocator.free(self.externals);
        allocator.free(self.out_start);
        allocator.free(self.out);
        allocator.free(self.out_site);
        allocator.free(self.in_start);
        allocator.free(self.in);
        allocator.free(self.in_site);
        self.* = .{};
    }

    pub fn nodeCount(self: *const CallGraph) usize {
        return self.function_count + self.externals.len;
    }

    pub fn isExternal(self: *const CallGraph, node: u32) bool {
        return node >= self.function_count;
    }

    pub fn externalName(self: *const CallGraph, node: u32) []const u8 {
        return self.externals[node - self.function_count];
    }

    pub fn callees(self: *const CallGraph, node: u32) []const u32 {
        return self.out[self.out_start[node]..self.out_start[node + 1]];
    }

    pub fn calleeSites(self: *const CallGraph, node: u32) []const u64 {
        return self.out_site[self.out_start[node]..self.out_start[node + 1]];
    }

    pub fn callers(self: *const CallGraph, node: u32) []const u32 {
        return self.in[self.in_start[node]..self.in_start[node + 1]];
    }

    pub fn callerSites(self: *const CallGraph, node: u32) []const u64 {
        return self.in_site[self.in_start[node]..self.in_start[node + 1]];
    }

    /// Import node for a library symbol name (`printf`, `printf@@GLIBC_2.2.5`).
    pub fn findExternal(self: *const CallGraph, name: []const u8) ?u32 {
        const base = baseName(name);
        for (self.externals, 0..) |external, index| {
            if (std.mem.eql(u8, external, base)) return @intCast(self.function_count + index);
        }
        return null;
    }
};

/// `printf@plt`, `printf@GLIBC_2.2.5` and `printf@@GLIBC_2.2.5` all name `printf`.
pub fn baseName(label: []const u8) []const u8 {
    const at = std.mem.indexOfScalar(u8, label, '@') orelse return label;
    return label[0..at];
}

pub const Branch = struct {
    site: u64,
    target: u64,
    label: []const u8,
    jump: bool,
    /// Memory-indirect call whose GOT slot objdump annotated with a symbol.
    indirect: bool,
};

const call_mnemonics = [_][]const u8{ "call", "callq", "bl", "blx" };
const jump_mnemonics = [_][]const u8{ "jmp", "jmpq", "b" };

fn isOneOf(word: []const u8, list: []const []const u8) bool {
    for (list) |candidate| if (std.mem.eql(u8, word, candidate)) return true;
    return false;
}

fn labelAfter(text: []const u8) []const u8 {
    const open = std.mem.indexOfScalar(u8, text, '<') orelse return "";
    const close = std.mem.lastIndexOfScalar(u8, text, '>') orelse return "";
    if (close <= open) return "";
    return text[open + 1 .. close];
}

fn parseBranch(line: []const u8) ?Branch {
    if (line.len == 0 or !std.ascii.isWhitespace(line[0])) return null;
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const address_text = std.mem.trim(u8, line[0..colon], " \t");
    const site = std.fmt.parseInt(u64, address_text, 16) catch return null;
    return parseInstruction(site, line[colon + 1 ..]);
}

/// Branch in one instruction's text (`call   1d80 <parse_header>`), as the
/// assembly pane stores it; null for anything that is not a call or jump.
pub fn parseInstruction(site: u64, instruction: []const u8) ?Branch {
    var text = std.mem.trim(u8, instruction, " \t\r");
    var mnemonic_end = std.mem.indexOfAny(u8, text, " \t") orelse return null;
    // `bnd jmp` / `notrack call` prefixes precede the real mnemonic.
    if (std.mem.eql(u8, text[0..mnemonic_end], "bnd") or std.mem.eql(u8, text[0..mnemonic_end], "notrack")) {
        text = std.mem.trimStart(u8, text[mnemonic_end..], " \t");
        mnemonic_end = std.mem.indexOfAny(u8, text, " \t") orelse return null;
    }
    const mnemonic = text[0..mnemonic_end];
    const jump = isOneOf(mnemonic, &jump_mnemonics);
    if (!jump and !isOneOf(mnemonic, &call_mnemonics)) return null;
    const operand = std.mem.trimStart(u8, text[mnemonic_end..], " \t");
    if (operand.len == 0) return null;
    var end: usize = 0;
    while (end < operand.len and std.ascii.isHex(operand[end])) : (end += 1) {}
    if (end != 0 and (end == operand.len or std.ascii.isWhitespace(operand[end]))) {
        const target = std.fmt.parseInt(u64, operand[0..end], 16) catch return null;
        return .{ .site = site, .target = target, .label = labelAfter(operand[end..]), .jump = jump, .indirect = false };
    }
    // `call *0x2fe2(%rip)  # 4018 <puts@GLIBC_2.2.5>` (AT&T) or
    // `call QWORD PTR [rip+0x2fe2]  # 4018 <puts@GLIBC_2.2.5>` (Intel).
    const hash = std.mem.indexOf(u8, operand, "# ") orelse return null;
    const label = labelAfter(operand[hash..]);
    if (label.len == 0) return null;
    return .{ .site = site, .target = 0, .label = label, .jump = jump, .indirect = true };
}

pub const Edge = struct { from: u32, to: u32, site: u64 };

fn edgeByFrom(_: void, a: Edge, b: Edge) bool {
    if (a.from != b.from) return a.from < b.from;
    if (a.to != b.to) return a.to < b.to;
    return a.site < b.site;
}

fn edgeByTo(_: void, a: Edge, b: Edge) bool {
    if (a.to != b.to) return a.to < b.to;
    if (a.from != b.from) return a.from < b.from;
    return a.site < b.site;
}

/// Function lookup by address over a span list; shared with `dataflow.zig`.
pub const Index = struct {
    spans: []const Span,
    order: []u32,
    starts: std.AutoHashMap(u64, u32),

    /// Aliases at one address collapse onto the first listed span.
    pub fn init(allocator: std.mem.Allocator, spans: []const Span) !Index {
        const order = try allocator.alloc(u32, spans.len);
        errdefer allocator.free(order);
        for (order, 0..) |*slot, index| slot.* = @intCast(index);
        std.mem.sort(u32, order, spans, struct {
            fn lessThan(list: []const Span, a: u32, b: u32) bool {
                if (list[a].address != list[b].address) return list[a].address < list[b].address;
                return a < b;
            }
        }.lessThan);
        var starts = std.AutoHashMap(u64, u32).init(allocator);
        errdefer starts.deinit();
        for (order) |symbol| {
            const entry = try starts.getOrPut(spans[symbol].address);
            if (!entry.found_existing) entry.value_ptr.* = symbol;
        }
        return .{ .spans = spans, .order = order, .starts = starts };
    }

    pub fn deinit(self: *Index, allocator: std.mem.Allocator) void {
        allocator.free(self.order);
        self.starts.deinit();
    }

    /// Function whose extent contains `address`: the nearest start at or
    /// below it, when the extent reaches.
    pub fn containing(self: *const Index, address: u64) ?u32 {
        var lo: usize = 0;
        var hi: usize = self.order.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.spans[self.order[mid]].address <= address) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const candidate = self.order[lo - 1];
        const span = self.spans[candidate];
        if (address - span.address >= model.instructionExtent(span.size)) return null;
        return self.starts.get(span.address);
    }
};

/// Builds the graph from complete `objdump -d` output. `spans` need not be
/// sorted; aliases at one address collapse onto the first listed symbol.
pub fn build(allocator: std.mem.Allocator, output: []const u8, spans: []const Span) !CallGraph {
    var index = try Index.init(allocator, spans);
    defer index.deinit(allocator);

    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var name_ids = std.StringHashMap(u32).init(allocator);
    defer name_ids.deinit();
    var edges: std.ArrayList(Edge) = .empty;
    defer edges.deinit(allocator);
    var truncated = false;
    const function_count: u32 = @intCast(spans.len);

    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const branch = parseBranch(line) orelse continue;
        const caller = index.containing(branch.site) orelse continue;
        var callee: ?u32 = null;
        var external: ?[]const u8 = null;
        if (branch.indirect) {
            external = branch.label;
        } else if (index.starts.get(branch.target)) |target| {
            // A jump to the caller's own entry is a loop, not a call.
            if (!(branch.jump and target == caller)) callee = target;
        } else if (std.mem.endsWith(u8, branch.label, "@plt")) {
            external = branch.label;
        } else if (!branch.jump and index.containing(branch.target) == null) {
            external = branch.label;
        }
        if (external) |label| {
            const base = baseName(label);
            if (base.len == 0 or base.len > 512 or std.mem.indexOfScalar(u8, base, '+') != null or base[0] == '.') continue;
            if (std.mem.startsWith(u8, base, "_GLOBAL_OFFSET_TABLE_")) continue;
            if (name_ids.get(base)) |id| {
                callee = function_count + id;
            } else {
                if (names.items.len >= max_externals) {
                    truncated = true;
                    continue;
                }
                const owned = try allocator.dupe(u8, base);
                names.append(allocator, owned) catch |err| {
                    allocator.free(owned);
                    return err;
                };
                const id: u32 = @intCast(names.items.len - 1);
                try name_ids.put(owned, id);
                callee = function_count + id;
            }
        }
        const to = callee orelse continue;
        if (edges.items.len >= max_edges) {
            truncated = true;
            break;
        }
        try edges.append(allocator, .{ .from = caller, .to = to, .site = branch.site });
    }

    const externals = try names.toOwnedSlice(allocator);
    errdefer {
        for (externals) |name| allocator.free(name);
        allocator.free(externals);
    }
    return fromEdges(allocator, spans.len, externals, edges.items, truncated);
}

/// Compressed graph over `function_count` functions plus `externals`
/// (owned by the result on success). `edges` is sorted in place; each
/// (from, to) pair keeps its first site.
pub fn fromEdges(allocator: std.mem.Allocator, function_count: usize, externals: [][]u8, edges_in: []Edge, truncated: bool) !CallGraph {
    std.mem.sort(Edge, edges_in, {}, edgeByFrom);
    var unique: usize = 0;
    for (edges_in) |edge| {
        if (unique != 0 and edges_in[unique - 1].from == edge.from and edges_in[unique - 1].to == edge.to) continue;
        edges_in[unique] = edge;
        unique += 1;
    }
    return fromDirected(allocator, function_count, externals, edges_in[0..unique], edges_in[0..unique], truncated);
}

/// Like `fromEdges`, but the out-adjacency comes from `forward` and the
/// in-adjacency from `backward` (value traces keep "where it goes" and
/// "where it comes from" apart). Both must be unique per (from, to) and are
/// sorted in place; the same slice may be passed twice. Input already in
/// (from, to, site) / (to, from, site) order keeps that order.
pub fn fromDirected(allocator: std.mem.Allocator, function_count: usize, externals: [][]u8, forward: []Edge, backward: []Edge, truncated: bool) !CallGraph {
    var graph = CallGraph{ .function_count = function_count, .truncated = truncated };
    errdefer graph.deinit(allocator);
    const node_count = function_count + externals.len;
    std.mem.sort(Edge, forward, {}, edgeByFrom);
    graph.out_start = try csr(allocator, forward, node_count, .from);
    graph.out = try allocator.alloc(u32, forward.len);
    graph.out_site = try allocator.alloc(u64, forward.len);
    for (forward, 0..) |edge, i| {
        graph.out[i] = edge.to;
        graph.out_site[i] = edge.site;
    }
    const edges = backward;
    std.mem.sort(Edge, edges, {}, edgeByTo);
    graph.in_start = try csr(allocator, edges, node_count, .to);
    graph.in = try allocator.alloc(u32, edges.len);
    graph.in_site = try allocator.alloc(u64, edges.len);
    for (edges, 0..) |edge, i| {
        graph.in[i] = edge.from;
        graph.in_site[i] = edge.site;
    }
    graph.externals = externals;
    return graph;
}

fn csr(allocator: std.mem.Allocator, edges: []const Edge, node_count: usize, comptime key: enum { from, to }) ![]u32 {
    const starts = try allocator.alloc(u32, node_count + 1);
    @memset(starts, 0);
    for (edges) |edge| starts[(if (key == .from) edge.from else edge.to) + 1] += 1;
    for (1..starts.len) |i| starts[i] += starts[i - 1];
    return starts;
}

const testing = std.testing;

// objdump separates address and instruction with a tab; spaces parse the same.
const sample =
    \\0000000000001bc0 <_start>:
    \\    1bdf: call   *0x194b(%rip)        # 3530 <__libc_start_main@GLIBC_2.34>
    \\0000000000001c20 <register_tm_clones>:
    \\    1c50: jmp    *%rax
    \\0000000000001cb0 <frame_dummy>:
    \\    1cb4: jmp    1c20 <register_tm_clones>
    \\0000000000001d80 <parse_header>:
    \\0000000000001dd0 <packet_parse>:
    \\    1df3: call   1d80 <parse_header>
    \\    1e3e: call   22b0 <__stack_chk_fail@plt>
    \\0000000000001e50 <decode_packet>:
    \\    1e62: call   1dd0 <packet_parse>
    \\0000000000001f00 <handle_client>:
    \\    1f45: jmp    1f4c <handle_client+0x4c>
    \\    1f50: call   1f00 <handle_client>
    \\00000000000020d0 <main>:
    \\    2118: call   1e50 <decode_packet>
    \\    2120: call   1e50 <decode_packet>
    \\    214b: call   1dd0 <packet_parse>
    \\    2150: bnd jmp 2320 <fclose@plt>
    \\    218e: call   QWORD PTR [rip+0x2fe2]        # 4018 <puts@GLIBC_2.2.5>
    \\    21d0: call   22b0 <__stack_chk_fail@plt>
    \\    21e0: call   *%rax
;

test "call graph links direct calls, tail jumps and imports both ways" {
    const spans = [_]Span{
        .{ .address = 0x1bc0, .size = 0x30 }, // 0 _start
        .{ .address = 0x1c20, .size = 0x40 }, // 1 register_tm_clones
        .{ .address = 0x1cb0, .size = 0x10 }, // 2 frame_dummy
        .{ .address = 0x1d80, .size = 0x50 }, // 3 parse_header
        .{ .address = 0x1dd0, .size = 0x80 }, // 4 packet_parse
        .{ .address = 0x1e50, .size = 0x30 }, // 5 decode_packet
        .{ .address = 0x1f00, .size = 0x70 }, // 6 handle_client
        .{ .address = 0x20d0, .size = 0x108 }, // 7 main
    };
    var graph = try build(testing.allocator, sample, &spans);
    defer graph.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 4), graph.externals.len);
    const start_libc = graph.findExternal("__libc_start_main").?;
    try testing.expectEqualSlices(u32, &.{start_libc}, graph.callees(0));
    // Tail call into another function's entry is an edge.
    try testing.expectEqualSlices(u32, &.{1}, graph.callees(2));
    // Duplicate calls collapse onto the first site.
    const main_callees = graph.callees(7);
    try testing.expectEqual(@as(usize, 5), main_callees.len);
    try testing.expectEqual(@as(u32, 4), main_callees[0]);
    try testing.expectEqual(@as(u32, 5), main_callees[1]);
    try testing.expectEqual(@as(u64, 0x2118), graph.calleeSites(7)[1]);
    try testing.expect(graph.findExternal("fclose@plt") != null);
    try testing.expect(graph.findExternal("puts@@GLIBC_2.2.5") != null);
    // Callers are the reverse adjacency, each with its call site.
    try testing.expectEqualSlices(u32, &.{ 5, 7 }, graph.callers(4));
    try testing.expectEqualSlices(u64, &.{ 0x1e62, 0x214b }, graph.callerSites(4));
    const stack_fail = graph.findExternal("__stack_chk_fail").?;
    try testing.expectEqualSlices(u32, &.{ 4, 7 }, graph.callers(stack_fail));
    // A local jump is not an edge; recursion is.
    try testing.expectEqualSlices(u32, &.{6}, graph.callees(6));
    try testing.expectEqualStrings("__libc_start_main", graph.externalName(start_libc));
}
