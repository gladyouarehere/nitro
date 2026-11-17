//! reverse/dataflow — static value traces across functions.
//!
//! The whole-image `objdump -d -M intel` text (the same pass the call graph
//! uses) is kept; a trace decodes only the functions it reaches. Each one
//! gets a flow-sensitive pass over its basic blocks that tracks registers,
//! stack slots relative to the entry stack pointer and globals. SysV x86-64
//! calls carry the traced data into callee parameters and back out through
//! return values; stores to globals hand it to every function that loads
//! them. A backward pass over the same instructions answers where the data
//! comes from. The result is a flow graph in the call graph's CSR shape, so
//! `callview` draws it.
//!
//! Precision limits (aliasing, out-parameters, indirect calls, other ABIs)
//! are listed under "Open challenges" in REVERSE_ENGINEERING.md.
const std = @import("std");
const callgraph = @import("callgraph.zig");
const model = @import("model.zig");

pub const max_analyses: usize = 50_000;
pub const max_edges: usize = 200_000;
const max_function_insns: usize = 100_000;
const max_slots: usize = 48;
/// Parameter slots: 0-5 integer registers, 6-13 stack arguments, 14-21 xmm0-7.
pub const param_count: usize = 22;

pub const access_read: u8 = 1;
pub const access_write: u8 = 2;
/// Traced data reaches an indirect call: the trace cannot follow it.
pub const access_indirect: u8 = 4;
/// Stored to, or loaded from, memory the pass cannot name.
pub const access_escape: u8 = 8;

/// What to trace.
pub const Seed = union(enum) {
    /// Bytes at `address` (a global, table or string). A non-empty `name`
    /// (or an address at a labelled symbol start) widens the match to every
    /// access objdump labels with that symbol.
    memory: struct { address: u64, name: []const u8 = "" },
    /// Parameter slot `index` of function node `function`.
    param: struct { function: u32, index: u8 },
    /// Return value of a function or import node, into its callers.
    result: u32,
    /// An immediate constant.
    constant: u64,
    /// A local variable at its assignment: whatever the last instruction in
    /// `lo..hi` (inclusive) of `function` that defines a register or stack
    /// slot leaves there.
    local: struct { function: u32, lo: u64, hi: u64 },
};

pub const EdgeKind = enum(u8) { arg, ret, load, store, use, global };

/// How the data crosses one edge (from → to).
pub const EdgeInfo = struct {
    kind: EdgeKind,
    /// Parameter slot for `.arg`.
    index: u8 = 0,
    /// Only through memory the pass cannot name precisely (a pointer deref).
    weak: bool = false,
    /// Global for `.global`.
    address: u64 = 0,
};

pub fn paramLabel(buf: []u8, index: u8) []const u8 {
    if (index < 14) return std.fmt.bufPrint(buf, "arg{d}", .{index + 1}) catch "arg";
    return std.fmt.bufPrint(buf, "farg{d}", .{index - 13}) catch "farg";
}

pub const Named = struct { address: u64, name: []u8 };

/// Everything about a trace except its graph: `callview` keeps this beside
/// the CSR graph it draws.
pub const Flow = struct {
    /// Parallel to the graph's `out`: forward edges, the seed moving on.
    info: []EdgeInfo = &.{},
    /// Parallel to the graph's `in`: backward edges, where it comes from.
    info_in: []EdgeInfo = &.{},
    /// Per node: `access_*` bits.
    access: []u8 = &.{},
    /// Per node: first instruction where the function touches the data.
    site: []u64 = &.{},
    globals: []Named = &.{},
    center: u32 = 0,
    /// Memory/constant seeds get a node of their own (the last external).
    seed_node: ?u32 = null,
    analyzed: usize = 0,
    truncated: bool = false,

    pub fn deinit(self: *Flow, allocator: std.mem.Allocator) void {
        allocator.free(self.info);
        allocator.free(self.info_in);
        allocator.free(self.access);
        allocator.free(self.site);
        for (self.globals) |entry| allocator.free(entry.name);
        allocator.free(self.globals);
        self.* = .{};
    }

    /// Forward edge from → to (the data moves on along it).
    pub fn edge(self: *const Flow, graph: *const callgraph.CallGraph, from: u32, to: u32) ?EdgeInfo {
        if (from + 1 >= graph.out_start.len) return null;
        const index = search(graph.out, graph.out_start[from], graph.out_start[from + 1], to) orelse return null;
        return self.info[index];
    }

    /// Backward edge from → to (data arriving toward the seed).
    pub fn edgeIn(self: *const Flow, graph: *const callgraph.CallGraph, from: u32, to: u32) ?EdgeInfo {
        if (to + 1 >= graph.in_start.len) return null;
        const index = search(graph.in, graph.in_start[to], graph.in_start[to + 1], from) orelse return null;
        return self.info_in[index];
    }

    fn search(list: []const u32, first: u32, last: u32, value: u32) ?usize {
        var lo: usize = first;
        var hi: usize = last;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (list[mid] == value) return mid;
            if (list[mid] < value) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    pub fn globalName(self: *const Flow, address: u64) ?[]const u8 {
        for (self.globals) |entry| if (entry.address == address) return entry.name;
        return null;
    }

    /// `arg2`, `ret`, `reads`, `via g_config`, ...
    pub fn edgeLabel(self: *const Flow, buf: []u8, info: EdgeInfo) []const u8 {
        return switch (info.kind) {
            .arg => paramLabel(buf, info.index),
            .ret => "ret",
            .load => "reads",
            .store => "writes",
            .use => "uses",
            .global => if (self.globalName(info.address)) |name|
                std.fmt.bufPrint(buf, "via {s}", .{name}) catch "via global"
            else
                std.fmt.bufPrint(buf, "via 0x{x}", .{info.address}) catch "via global",
        };
    }
};

pub const Trace = struct {
    /// Every program function and import, plus the seed node. Edges point
    /// the way the data moves.
    graph: callgraph.CallGraph = .{},
    flow: Flow = .{},

    pub fn deinit(self: *Trace, allocator: std.mem.Allocator) void {
        self.graph.deinit(allocator);
        self.flow.deinit(allocator);
    }

    /// Either direction: forward first.
    pub fn edge(self: *const Trace, from: u32, to: u32) ?EdgeInfo {
        return self.flow.edge(&self.graph, from, to) orelse self.flow.edgeIn(&self.graph, from, to);
    }
};

// ---- registers and operands ---------------------------------------------

const no_reg: u8 = 0xff;
const rip_reg: u8 = 0xfe;
const rsp: u8 = 4;
const rbp: u8 = 5;
const xmm0: u8 = 16;
const int_args = [6]u8{ 7, 6, 2, 1, 8, 9 };
const caller_saved = [_]u8{ 0, 1, 2, 6, 7, 8, 9, 10, 11 };
const no_node: u32 = std.math.maxInt(u32);
const no_index: u32 = std.math.maxInt(u32);
const all_params: u32 = (1 << param_count) - 1;

// Taint bits: what the location holds, and where it came from.
const V: u8 = 1; // the traced value (or something computed from it)
const P: u8 = 2; // a pointer at traced memory
const WEAK: u8 = 4; // only through a pointer deref the pass cannot name
const FROM_PARAM: u8 = 8; // arrived through this function's parameters
const SEED: u8 = 16; // the seed itself, independent of the caller
const data_bits = V | P | WEAK;
const color_bits = FROM_PARAM | SEED;
const live = V | P;

fn regId(name: []const u8) u8 {
    const families = [_][5][]const u8{
        .{ "rax", "eax", "ax", "al", "ah" }, .{ "rcx", "ecx", "cx", "cl", "ch" },
        .{ "rdx", "edx", "dx", "dl", "dh" }, .{ "rbx", "ebx", "bx", "bl", "bh" },
        .{ "rsp", "esp", "sp", "spl", "" },  .{ "rbp", "ebp", "bp", "bpl", "" },
        .{ "rsi", "esi", "si", "sil", "" },  .{ "rdi", "edi", "di", "dil", "" },
    };
    for (families, 0..) |family, id| {
        for (family) |alias| if (alias.len != 0 and std.mem.eql(u8, alias, name)) return @intCast(id);
    }
    if (std.mem.eql(u8, name, "rip")) return rip_reg;
    if (name.len >= 2 and name[0] == 'r' and std.ascii.isDigit(name[1])) {
        var end: usize = 1;
        while (end < name.len and std.ascii.isDigit(name[end])) : (end += 1) {}
        const n = std.fmt.parseInt(u8, name[1..end], 10) catch return no_reg;
        const suffix = name[end..];
        if (n >= 8 and n <= 15 and (suffix.len == 0 or (suffix.len == 1 and std.mem.indexOfScalar(u8, "dwb", suffix[0]) != null))) return n;
        return no_reg;
    }
    if (name.len > 3 and (std.mem.startsWith(u8, name, "xmm") or std.mem.startsWith(u8, name, "ymm") or std.mem.startsWith(u8, name, "zmm"))) {
        const n = std.fmt.parseInt(u8, name[3..], 10) catch return no_reg;
        return if (n < 16) xmm0 + n else no_reg;
    }
    return no_reg;
}

fn parseHex(text: []const u8) ?u64 {
    const t = std.mem.trim(u8, text, " \t");
    const digits = if (std.mem.startsWith(u8, t, "0x")) t[2..] else t;
    if (digits.len == 0 or digits.len > 16) return null;
    return std.fmt.parseInt(u64, digits, 16) catch null;
}

const OperandKind = enum(u8) { none, reg, imm, mem };
const Operand = struct { kind: OperandKind = .none, reg: u8 = no_reg, imm: u64 = 0 };
const Mem = struct { base: u8 = no_reg, index: u8 = no_reg, disp: i64 = 0, abs: ?u64 = null, tls: bool = false };
const Loc = union(enum) { none, stack: i64, global: u64, deref: struct { base: u8, index: u8 } };

fn parseAddress(inner: []const u8, mem: *Mem) void {
    var i: usize = 0;
    var negative = false;
    while (i <= inner.len) {
        var j = i;
        while (j < inner.len and inner[j] != '+' and inner[j] != '-') : (j += 1) {}
        const term = std.mem.trim(u8, inner[i..j], " ");
        if (std.mem.indexOfScalar(u8, term, '*')) |star| {
            mem.index = regId(term[0..star]);
        } else if (std.mem.startsWith(u8, term, "0x")) {
            const value: i64 = @bitCast(parseHex(term) orelse 0);
            mem.disp +%= if (negative) -%value else value;
        } else if (term.len != 0) {
            const reg = regId(term);
            if (mem.base == no_reg) mem.base = reg else mem.index = reg;
        }
        if (j >= inner.len) break;
        negative = inner[j] == '-';
        i = j + 1;
    }
}

fn parseOperand(raw: []const u8, comment: ?u64, mem: *Mem) Operand {
    var t = std.mem.trim(u8, raw, " \t");
    if (std.mem.indexOfScalar(u8, t, '{')) |brace| t = std.mem.trimEnd(u8, t[0..brace], " "); // AVX-512 masks
    if (t.len == 0) return .{};
    if (std.mem.indexOf(u8, t, "PTR ")) |p| t = std.mem.trimStart(u8, t[p + 4 ..], " ");
    var segment: ?u8 = null;
    if (t.len > 3 and t[2] == ':' and t[1] == 's') {
        segment = t[0];
        t = t[3..];
    }
    const tls = if (segment) |s| s == 'f' or s == 'g' else false;
    if (t.len != 0 and t[0] == '[') {
        const close = std.mem.lastIndexOfScalar(u8, t, ']') orelse return .{};
        var m = Mem{ .tls = tls };
        parseAddress(t[1..close], &m);
        if (m.base == rip_reg) {
            m.base = no_reg;
            m.abs = comment;
            if (comment == null) m.tls = true; // unresolvable: never a named location
        }
        mem.* = m;
        return .{ .kind = .mem };
    }
    if (segment != null) {
        const value = parseHex(t) orelse return .{};
        mem.* = .{ .tls = tls, .abs = if (tls) null else value };
        return .{ .kind = .mem };
    }
    if (std.mem.startsWith(u8, t, "0x")) return .{ .kind = .imm, .imm = parseHex(t) orelse return .{} };
    return .{ .kind = .reg, .reg = regId(t) };
}

/// `# 45c8 <fixture_sink>` → 0x45c8 and `fixture_sink`.
fn parseComment(text: []const u8) struct { address: ?u64, label: []const u8 } {
    const t = std.mem.trim(u8, text, " \t");
    const space = std.mem.indexOfAny(u8, t, " \t") orelse t.len;
    const address = parseHex(t[0..space]);
    const open = std.mem.indexOfScalar(u8, t, '<') orelse return .{ .address = address, .label = "" };
    const close = std.mem.lastIndexOfScalar(u8, t, '>') orelse return .{ .address = address, .label = "" };
    return .{ .address = address, .label = if (close > open) t[open + 1 .. close] else "" };
}

// ---- instructions --------------------------------------------------------

const Op = enum(u8) { move, cmove, lea, compare, arith, push, pop, leave, ret, call, jump, jcc, ijump, xchg, muldiv, widen_rdx, setcc, nop, movs, stos, lods, scas, syscall };
const Alu = enum(u8) { other, add, sub, and_ };

const Insn = struct {
    address: u64,
    op: Op,
    alu: Alu = .other,
    n: u8 = 0,
    ops: [3]Operand = .{ .{}, .{}, .{} },
    mem: Mem = .{},
    /// Clearing idiom (`xor eax,eax`): the result depends on nothing.
    clears: bool = false,
    /// After the call the function returns (tail call); `cond` keeps going.
    tail: bool = false,
    cond: bool = false,
    callee: u32 = no_node,
    jump_address: u64 = 0,
    target: u32 = no_index,
    // Filled by the machine pass:
    loc: Loc = .none,
    stack_slot: ?i64 = null,
    sp: ?i64 = null,
    /// Calls: parameter slots the call passes (`Func.arity`).
    args: u32 = all_params,

    fn memOperand(self: *const Insn) bool {
        for (self.ops[0..self.n]) |operand| if (operand.kind == .mem) return true;
        return false;
    }
};

/// Where an instruction leaves the value it computes (a local seed).
const Dest = union(enum) { reg: u8, slot: i64 };

fn defOf(insn: *const Insn) ?Dest {
    switch (insn.op) {
        .call, .muldiv => return .{ .reg = 0 },
        .move, .cmove, .lea, .arith, .pop, .setcc => {},
        else => return null,
    }
    if (insn.n == 0) return null;
    return switch (insn.ops[0].kind) {
        .reg => if (insn.ops[0].reg == rsp or insn.ops[0].reg == rbp) null else .{ .reg = insn.ops[0].reg },
        .mem => if (insn.loc == .stack) .{ .slot = insn.loc.stack } else null,
        else => null,
    };
}

const prefixes = [_][]const u8{ "lock", "rep", "repz", "repe", "repnz", "repne", "bnd", "notrack", "data16", "addr32", "cs", "ds", "es", "ss", "fs", "gs", "xacquire", "xrelease" };

fn isPrefix(word: []const u8) bool {
    if (std.mem.startsWith(u8, word, "rex")) return true;
    for (prefixes) |prefix| if (std.mem.eql(u8, word, prefix)) return true;
    return false;
}

fn startsWithAny(text: []const u8, list: []const []const u8) bool {
    for (list) |prefix| if (std.mem.startsWith(u8, text, prefix)) return true;
    return false;
}

fn eqlAny(text: []const u8, list: []const []const u8) bool {
    for (list) |word| if (std.mem.eql(u8, text, word)) return true;
    return false;
}

fn classify(m: []const u8, n: usize, operands: []const u8) Op {
    if (std.mem.eql(u8, m, "lea")) return .lea;
    if (std.mem.startsWith(u8, m, "cmov")) return .cmove;
    const string_op = n == 0 or std.mem.indexOf(u8, operands, "es:") != null or std.mem.indexOf(u8, operands, "ds:[rsi]") != null;
    if (string_op and m.len >= 4 and m.len <= 5) {
        const base = m[0..4];
        if (m.len == 4 or std.mem.indexOfScalar(u8, "bwdq", m[4]) != null) {
            if (std.mem.eql(u8, base, "movs")) return .movs;
            if (std.mem.eql(u8, base, "stos")) return .stos;
            if (std.mem.eql(u8, base, "lods")) return .lods;
            if (std.mem.eql(u8, base, "scas") or std.mem.eql(u8, base, "cmps")) return .scas;
        }
    }
    if (startsWithAny(m, &.{ "mov", "vmov", "cvt", "vcvt", "pmovzx", "pmovsx", "vpmovzx", "vpmovsx", "vbroadcast", "vpbroadcast", "lddqu", "vlddqu" }))
        return if (n >= 3) .arith else .move;
    if (eqlAny(m, &.{ "cmp", "test", "bt", "ucomiss", "ucomisd", "comiss", "comisd", "vucomiss", "vucomisd", "vcomiss", "vcomisd", "ptest", "vptest" })) return .compare;
    if (std.mem.eql(u8, m, "push")) return .push;
    if (std.mem.eql(u8, m, "pop")) return .pop;
    if (std.mem.eql(u8, m, "leave")) return .leave;
    if (eqlAny(m, &.{ "ret", "retq", "retn" })) return .ret;
    if (eqlAny(m, &.{ "xchg" })) return .xchg;
    if (eqlAny(m, &.{ "mul", "div", "idiv" }) or (std.mem.eql(u8, m, "imul") and n == 1)) return .muldiv;
    if (eqlAny(m, &.{ "cdq", "cqo", "cwd" })) return .widen_rdx;
    if (std.mem.startsWith(u8, m, "set") and n == 1) return .setcc;
    if (std.mem.eql(u8, m, "syscall")) return .syscall;
    if (std.mem.startsWith(u8, m, "nop") or startsWithAny(m, &.{ "endbr", "prefetch", "clflush" }) or
        eqlAny(m, &.{ "hlt", "ud2", "int3", "pause", "lfence", "mfence", "sfence", "cdqe", "cwde", "cbw" })) return .nop;
    return .arith;
}

fn clearingIdiom(m: []const u8, insn: *const Insn) bool {
    if (!(std.mem.indexOf(u8, m, "xor") != null or startsWithAny(m, &.{ "sub", "psub", "vpsub", "pcmpeq", "vpcmpeq", "sbb" }))) return false;
    const same = struct {
        fn f(a: Operand, b: Operand) bool {
            return a.kind == .reg and b.kind == .reg and a.reg == b.reg and a.reg != no_reg;
        }
    }.f;
    if (insn.n == 2) return same(insn.ops[0], insn.ops[1]);
    if (insn.n == 3) return same(insn.ops[1], insn.ops[2]);
    return false;
}

// ---- program -------------------------------------------------------------

const Header = struct { address: u64, offset: usize };
const Ref = struct { value: u64, function: u32, immediate: bool };
pub const Range = struct { lo: u64, hi: u64 };
const LabelRange = struct { lo: u64, hi: u64, name: []const u8 };

fn refLess(_: void, a: Ref, b: Ref) bool {
    if (a.value != b.value) return a.value < b.value;
    if (a.function != b.function) return a.function < b.function;
    return @intFromBool(a.immediate) < @intFromBool(b.immediate);
}

/// The whole image, decoded lazily per function. Built once per binary on
/// the analysis worker and reused by every trace.
pub const Program = struct {
    text: []u8,
    spans: []callgraph.Span,
    calls: callgraph.CallGraph,
    index: callgraph.Index,
    headers: []Header,
    /// Unique (value, function): memory addresses and immediates.
    refs: []Ref,
    /// Symbol extents seen in objdump's `# addr <name+off>` comments.
    labels: []LabelRange,
    externals: std.StringHashMapUnmanaged(u32),
    x86_64: bool,

    /// Takes ownership of `text` and `spans` on success.
    pub fn init(allocator: std.mem.Allocator, text: []u8, spans: []callgraph.Span) !Program {
        var calls = try callgraph.build(allocator, text, spans);
        errdefer calls.deinit(allocator);
        var index = try callgraph.Index.init(allocator, spans);
        errdefer index.deinit(allocator);
        var externals: std.StringHashMapUnmanaged(u32) = .empty;
        errdefer externals.deinit(allocator);
        for (calls.externals, 0..) |name, i| try externals.put(allocator, name, @intCast(calls.function_count + i));

        var headers: std.ArrayList(Header) = .empty;
        defer headers.deinit(allocator);
        var refs: std.ArrayList(Ref) = .empty;
        defer refs.deinit(allocator);
        var label_map: std.StringHashMapUnmanaged(Range) = .empty;
        defer label_map.deinit(allocator);

        var offset: usize = 0;
        while (offset < text.len) {
            const end = std.mem.indexOfScalarPos(u8, text, offset, '\n') orelse text.len;
            const line = text[offset..end];
            const next = @min(end + 1, text.len);
            defer offset = next;
            if (line.len == 0) continue;
            if (!std.ascii.isWhitespace(line[0])) {
                if (std.mem.endsWith(u8, line, ">:")) {
                    const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
                    const address = std.fmt.parseInt(u64, line[0..space], 16) catch continue;
                    try headers.append(allocator, .{ .address = address, .offset = next });
                }
                continue;
            }
            const parsed = splitLine(line) orelse continue;
            const function = index.containing(parsed.address) orelse continue;
            var comment_address: ?u64 = null;
            var body = parsed.text;
            if (std.mem.indexOfScalar(u8, body, '#')) |hash| {
                const comment = parseComment(body[hash + 1 ..]);
                comment_address = comment.address;
                body = body[0..hash];
                if (comment.address) |address| if (comment.label.len != 0) {
                    var name = comment.label;
                    var off: u64 = 0;
                    if (std.mem.lastIndexOfScalar(u8, name, '+')) |plus| {
                        off = parseHex(name[plus + 1 ..]) orelse 0;
                        name = name[0..plus];
                    }
                    if (name.len != 0 and off <= address) {
                        const entry = try label_map.getOrPut(allocator, name);
                        const lo = address - off;
                        if (!entry.found_existing) entry.value_ptr.* = .{ .lo = lo, .hi = address + 8 } else {
                            entry.value_ptr.lo = @min(entry.value_ptr.lo, lo);
                            entry.value_ptr.hi = @max(entry.value_ptr.hi, address + 8);
                        }
                    }
                };
            }
            const words = mnemonicOf(body);
            if (words.mnemonic.len == 0 or words.mnemonic[0] == 'j' or std.mem.startsWith(u8, words.mnemonic, "call") or std.mem.startsWith(u8, words.mnemonic, "loop")) continue;
            var operands = std.mem.splitScalar(u8, words.rest, ',');
            while (operands.next()) |raw| {
                var mem = Mem{};
                const operand = parseOperand(raw, comment_address, &mem);
                switch (operand.kind) {
                    .imm => try refs.append(allocator, .{ .value = operand.imm, .function = function, .immediate = true }),
                    .mem => if (mem.abs) |address| try refs.append(allocator, .{ .value = address, .function = function, .immediate = false }),
                    else => {},
                }
            }
        }
        std.mem.sort(Header, headers.items, {}, struct {
            fn lessThan(_: void, a: Header, b: Header) bool {
                return a.address < b.address;
            }
        }.lessThan);
        std.mem.sort(Ref, refs.items, {}, refLess);
        var unique: usize = 0;
        for (refs.items) |ref| {
            if (unique != 0 and std.meta.eql(refs.items[unique - 1], ref)) continue;
            refs.items[unique] = ref;
            unique += 1;
        }
        refs.shrinkRetainingCapacity(unique);

        const labels = try allocator.alloc(LabelRange, label_map.count());
        errdefer allocator.free(labels);
        var it = label_map.iterator();
        var i: usize = 0;
        while (it.next()) |entry| : (i += 1) labels[i] = .{ .lo = entry.value_ptr.lo, .hi = entry.value_ptr.hi, .name = entry.key_ptr.* };
        std.mem.sort(LabelRange, labels, {}, struct {
            fn lessThan(_: void, a: LabelRange, b: LabelRange) bool {
                if (a.lo != b.lo) return a.lo < b.lo;
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);
        const owned_headers = try headers.toOwnedSlice(allocator);
        errdefer allocator.free(owned_headers);
        const owned_refs = try refs.toOwnedSlice(allocator);
        return .{
            .text = text,
            .spans = spans,
            .calls = calls,
            .index = index,
            .headers = owned_headers,
            .refs = owned_refs,
            .labels = labels,
            .externals = externals,
            .x86_64 = std.mem.indexOf(u8, text[0..@min(text.len, 4096)], "x86-64") != null,
        };
    }

    pub fn deinit(self: *Program, allocator: std.mem.Allocator) void {
        self.calls.deinit(allocator);
        self.index.deinit(allocator);
        self.externals.deinit(allocator);
        allocator.free(self.headers);
        allocator.free(self.refs);
        allocator.free(self.labels);
        allocator.free(self.text);
        allocator.free(self.spans);
        self.* = undefined;
    }

    pub fn functionAt(self: *const Program, address: u64) ?u32 {
        return self.index.starts.get(address);
    }

    pub fn externalNode(self: *const Program, name: []const u8) ?u32 {
        return self.externals.get(callgraph.baseName(name));
    }

    /// Label whose observed extent contains `address`.
    pub fn labelAt(self: *const Program, address: u64) ?LabelRange {
        var lo: usize = 0;
        var hi: usize = self.labels.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.labels[mid].lo <= address) lo = mid + 1 else hi = mid;
        }
        var i = lo;
        // Overlapping extents: the nearest start that still reaches.
        while (i > 0 and lo - i < 8) {
            i -= 1;
            if (address < self.labels[i].hi) return self.labels[i];
        }
        return null;
    }

    /// Bytes a memory seed covers: a named symbol's observed extent, the
    /// extent of the symbol starting exactly at `address`, or that byte.
    pub fn memoryRange(self: *const Program, address: u64, name: []const u8) ?Range {
        if (name.len != 0) {
            for (self.labels) |label| if (std.mem.eql(u8, label.name, name)) return .{ .lo = label.lo, .hi = label.hi };
        }
        if (address == 0) return null;
        if (self.labelAt(address)) |label| if (label.lo == address) return .{ .lo = label.lo, .hi = label.hi };
        return .{ .lo = address, .hi = address + 1 };
    }

    /// Key that groups every access to one global symbol.
    fn globalKey(self: *const Program, address: u64) u64 {
        return if (self.labelAt(address)) |label| label.lo else address;
    }

    fn refsIn(self: *const Program, lo: u64, hi: u64) []const Ref {
        var first: usize = 0;
        var last: usize = self.refs.len;
        while (first < last) {
            const mid = first + (last - first) / 2;
            if (self.refs[mid].value < lo) first = mid + 1 else last = mid;
        }
        var end = first;
        while (end < self.refs.len and self.refs[end].value < hi) : (end += 1) {}
        return self.refs[first..end];
    }

    pub fn trace(self: *const Program, gpa: std.mem.Allocator, seed: Seed) !Trace {
        if (!self.x86_64) return error.UnsupportedArchitecture;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        var tracer = try Tracer.init(arena_state.allocator(), self, seed);
        try tracer.start();
        try tracer.runForward();
        try tracer.runBackward();
        try tracer.linkGlobals();
        return tracer.finish(gpa);
    }

    // ---- decoding --------------------------------------------------------

    fn decode(self: *const Program, arena: std.mem.Allocator, function: u32) !?Func {
        const span = self.spans[function];
        var hi = span.address + model.instructionExtent(span.size);
        // The next function start bounds a guessed extent.
        {
            var lo: usize = 0;
            var top: usize = self.index.order.len;
            while (lo < top) {
                const mid = lo + (top - lo) / 2;
                if (self.spans[self.index.order[mid]].address <= span.address) lo = mid + 1 else top = mid;
            }
            if (lo < self.index.order.len) hi = @min(hi, self.spans[self.index.order[lo]].address);
        }
        var offset: usize = 0;
        {
            var lo: usize = 0;
            var top: usize = self.headers.len;
            while (lo < top) {
                const mid = lo + (top - lo) / 2;
                if (self.headers[mid].address <= span.address) lo = mid + 1 else top = mid;
            }
            if (lo > 0) offset = self.headers[lo - 1].offset;
        }
        var insns: std.ArrayList(Insn) = .empty;
        while (offset < self.text.len) {
            const end = std.mem.indexOfScalarPos(u8, self.text, offset, '\n') orelse self.text.len;
            const line = self.text[offset..end];
            offset = end + 1;
            if (line.len == 0 or !std.ascii.isWhitespace(line[0])) continue;
            const parsed = splitLine(line) orelse continue;
            if (parsed.address < span.address) continue;
            if (parsed.address >= hi) break;
            if (insns.items.len >= max_function_insns) return null;
            try insns.append(arena, self.parseInsn(parsed.address, parsed.text, span.address, hi));
        }
        if (insns.items.len == 0) return null;
        return try Func.build(arena, insns.items);
    }

    fn parseInsn(self: *const Program, address: u64, raw: []const u8, lo: u64, hi: u64) Insn {
        var insn = Insn{ .address = address, .op = .nop };
        var body = std.mem.trim(u8, raw, " \t\r");
        const full = body;
        var comment_address: ?u64 = null;
        if (std.mem.indexOfScalar(u8, body, '#')) |hash| {
            comment_address = parseComment(body[hash + 1 ..]).address;
            body = std.mem.trimEnd(u8, body[0..hash], " \t");
        }
        var words = mnemonicOf(body);
        while (isPrefix(words.mnemonic) and words.rest.len != 0) words = mnemonicOf(words.rest);
        const m = words.mnemonic;
        if (m.len == 0 or std.mem.eql(u8, m, "(bad)")) return insn;

        const is_call = std.mem.eql(u8, m, "call") or std.mem.eql(u8, m, "callq");
        const is_jump = std.mem.eql(u8, m, "jmp") or std.mem.eql(u8, m, "jmpq");
        if (is_call or is_jump) {
            const from = full[@intFromPtr(m.ptr) - @intFromPtr(full.ptr) ..];
            const branch = callgraph.parseInstruction(address, from);
            if (is_call) {
                insn.op = .call;
                if (branch) |b| insn.callee = self.resolveCallee(b);
                return insn;
            }
            const b = branch orelse {
                insn.op = .ijump;
                return insn;
            };
            if (!b.indirect and b.target >= lo and b.target < hi) {
                insn.op = .jump;
                insn.jump_address = b.target;
                return insn;
            }
            insn.op = .call;
            insn.tail = true;
            insn.callee = self.resolveCallee(b);
            return insn;
        }
        if (m[0] == 'j' or std.mem.startsWith(u8, m, "loop")) {
            const target = parseHex(words.rest[0 .. std.mem.indexOfAny(u8, words.rest, " <") orelse words.rest.len]) orelse return insn;
            if (target >= lo and target < hi) {
                insn.op = .jcc;
                insn.jump_address = target;
            } else {
                // Conditional tail call (`jne <free@plt>`).
                const label = std.mem.trim(u8, words.rest[(std.mem.indexOfScalar(u8, words.rest, '<') orelse words.rest.len)..], "<> ");
                insn.op = .call;
                insn.tail = true;
                insn.cond = true;
                insn.callee = self.resolveCallee(.{ .site = address, .target = target, .label = label, .jump = true, .indirect = false });
            }
            return insn;
        }

        var count: usize = 0;
        var operands = std.mem.splitScalar(u8, words.rest, ',');
        while (operands.next()) |text| {
            if (std.mem.trim(u8, text, " \t").len == 0) continue;
            if (count == 3) break;
            insn.ops[count] = parseOperand(text, comment_address, &insn.mem);
            count += 1;
        }
        insn.n = @intCast(count);
        insn.op = classify(m, count, words.rest);
        if (std.mem.eql(u8, m, "add")) insn.alu = .add else if (std.mem.eql(u8, m, "sub")) insn.alu = .sub else if (std.mem.eql(u8, m, "and")) insn.alu = .and_;
        if (insn.op == .arith) insn.clears = clearingIdiom(m, &insn);
        return insn;
    }

    fn resolveCallee(self: *const Program, branch: callgraph.Branch) u32 {
        if (branch.indirect) return self.externalNode(branch.label) orelse no_node;
        if (self.index.starts.get(branch.target)) |function| return function;
        if (std.mem.endsWith(u8, branch.label, "@plt") or self.index.containing(branch.target) == null)
            return self.externalNode(branch.label) orelse no_node;
        return no_node;
    }
};

fn splitLine(line: []const u8) ?struct { address: u64, text: []const u8 } {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
    const address = std.fmt.parseInt(u64, std.mem.trim(u8, line[0..colon], " \t"), 16) catch return null;
    const text = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
    if (text.len == 0 or std.mem.eql(u8, text, "...")) return null;
    return .{ .address = address, .text = text };
}

fn mnemonicOf(text: []const u8) struct { mnemonic: []const u8, rest: []const u8 } {
    const t = std.mem.trimStart(u8, text, " \t");
    const end = std.mem.indexOfAny(u8, t, " \t") orelse t.len;
    return .{ .mnemonic = t[0..end], .rest = std.mem.trim(u8, t[end..], " \t") };
}

fn regBit(r: u8) u32 {
    return if (r < 32) @as(u32, 1) << @intCast(r) else 0;
}

fn operandRegs(insn: *const Insn, first: usize) u32 {
    var mask: u32 = 0;
    for (insn.ops[first..insn.n]) |operand| if (operand.kind == .reg) {
        mask |= regBit(operand.reg);
    };
    return mask;
}

/// Registers an instruction reads (address registers included).
fn readsOf(insn: *const Insn) u32 {
    var mask: u32 = if (insn.memOperand()) regBit(insn.mem.base) | regBit(insn.mem.index) else 0;
    switch (insn.op) {
        .move, .lea, .setcc, .pop => mask |= operandRegs(insn, @min(1, insn.n)),
        .arith => if (!insn.clears) {
            mask |= operandRegs(insn, 0);
        },
        .cmove, .compare, .xchg, .push => mask |= operandRegs(insn, 0),
        .muldiv => mask |= regBit(0) | regBit(2) | operandRegs(insn, 0),
        .widen_rdx => mask |= regBit(0),
        .movs => mask |= regBit(6) | regBit(7),
        .stos, .scas => mask |= regBit(0) | regBit(7),
        .lods => mask |= regBit(6),
        else => {},
    }
    return mask;
}

/// Registers an instruction overwrites.
fn writesOf(insn: *const Insn) u32 {
    const dst: u32 = if (insn.n != 0 and insn.ops[0].kind == .reg) regBit(insn.ops[0].reg) else 0;
    return switch (insn.op) {
        .move, .cmove, .lea, .setcc, .pop => dst,
        .arith => if (insn.n != 0) dst else 0,
        .xchg => operandRegs(insn, 0),
        .muldiv => regBit(0) | regBit(2),
        .widen_rdx => regBit(2),
        .lods => regBit(0),
        .syscall => regBit(0) | regBit(1) | regBit(11),
        .call => blk: {
            var mask: u32 = 0xffff_0000; // every xmm register
            for (caller_saved) |r| mask |= regBit(r);
            break :blk mask;
        },
        else => 0,
    };
}

/// The memory operand is the destination of a store.
fn writesMemoryDst(insn: *const Insn) bool {
    if (insn.n == 0 or insn.ops[0].kind != .mem) return false;
    return switch (insn.op) {
        .move, .arith, .xchg, .cmove, .setcc => true,
        else => false,
    };
}

/// A store that does not read its destination first (`mov [x], y`).
fn storesOnly(insn: *const Insn) bool {
    return writesMemoryDst(insn) and (insn.op == .move or insn.op == .setcc);
}

// ---- control flow and the machine pass ----------------------------------

const Block = struct { first: u32, end: u32, succ: []u32 = &.{}, pred: []u32 = &.{} };

const Func = struct {
    insns: []Insn,
    blocks: []Block,
    /// Parameter slots the function reads before writing them.
    params_used: u32 = all_params,

    fn build(arena: std.mem.Allocator, insns: []Insn) !Func {
        const count = insns.len;
        const find = struct {
            fn f(list: []const Insn, address: u64) u32 {
                var lo: usize = 0;
                var hi: usize = list.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    if (list[mid].address < address) lo = mid + 1 else hi = mid;
                }
                return if (lo < list.len and list[lo].address == address) @intCast(lo) else no_index;
            }
        }.f;
        const leader = try arena.alloc(bool, count);
        @memset(leader, false);
        leader[0] = true;
        for (insns, 0..) |*insn, i| {
            switch (insn.op) {
                .jump, .jcc => {
                    insn.target = find(insns, insn.jump_address);
                    if (insn.target != no_index) leader[insn.target] = true;
                },
                else => {},
            }
            const ends = switch (insn.op) {
                .jump, .jcc, .ijump, .ret => true,
                .call => insn.tail,
                else => false,
            };
            if (ends and i + 1 < count) leader[i + 1] = true;
        }
        var blocks: std.ArrayList(Block) = .empty;
        const block_of = try arena.alloc(u32, count);
        for (0..count) |i| {
            if (leader[i]) try blocks.append(arena, .{ .first = @intCast(i), .end = @intCast(i + 1) }) else blocks.items[blocks.items.len - 1].end = @intCast(i + 1);
            block_of[i] = @intCast(blocks.items.len - 1);
        }
        const list = blocks.items;
        var has_ijump = false;
        var pred_count = try arena.alloc(u32, list.len);
        @memset(pred_count, 0);
        for (list, 0..) |*block, b| {
            const last = insns[block.end - 1];
            var succ: [2]u32 = undefined;
            var n: usize = 0;
            const next: ?u32 = if (b + 1 < list.len) @intCast(b + 1) else null;
            switch (last.op) {
                .jump => if (last.target != no_index) {
                    succ[n] = block_of[last.target];
                    n += 1;
                },
                .jcc => {
                    if (last.target != no_index) {
                        succ[n] = block_of[last.target];
                        n += 1;
                    }
                    if (next) |value| {
                        succ[n] = value;
                        n += 1;
                    }
                },
                .ijump => has_ijump = true,
                .ret => {},
                .call => if (!last.tail or last.cond) if (next) |value| {
                    succ[n] = value;
                    n += 1;
                },
                else => if (next) |value| {
                    succ[n] = value;
                    n += 1;
                },
            }
            block.succ = try arena.dupe(u32, succ[0..n]);
            for (block.succ) |s| pred_count[s] += 1;
        }
        if (has_ijump) {
            // Jump-table targets: blocks nothing else reaches.
            var orphans: std.ArrayList(u32) = .empty;
            for (pred_count[1..], 1..) |n, b| if (n == 0) try orphans.append(arena, @intCast(b));
            for (list) |*block| {
                if (insns[block.end - 1].op != .ijump) continue;
                block.succ = orphans.items;
                for (orphans.items) |s| pred_count[s] += 1;
            }
        }
        for (list, 0..) |*block, b| {
            _ = b;
            block.pred = try arena.alloc(u32, pred_count[@intCast(block - list.ptr)]);
        }
        @memset(pred_count, 0);
        for (list, 0..) |block, b| {
            for (block.succ) |s| {
                list[s].pred[pred_count[s]] = @intCast(b);
                pred_count[s] += 1;
            }
        }
        var func = Func{ .insns = insns, .blocks = list };
        try func.machinePass(arena);
        func.arity();
        return func;
    }

    /// Which parameters this function reads, and which arguments each call
    /// passes. A register still holding an unrelated value at a call is not
    /// an argument: SysV arguments are a prefix (rdi, rsi, rdx, ...), so a
    /// call passes the registers up to the highest one written in its block
    /// since the previous call; lower ones it did not write are passed
    /// through. Tail calls pass every argument register still unwritten.
    /// shortcut: linear in address order, not per path; arguments set up in
    /// an earlier block or reused across calls are missed (see open challenges).
    fn arity(self: *Func) void {
        var defined: u32 = 0;
        var used: u32 = 0;
        var stack_written: u8 = 0; // incoming stack parameters overwritten
        for (self.blocks) |block| {
            var written: u32 = 0;
            var stores: [8]i64 = undefined; // stack stores since the last call
            var store_count: usize = 0;
            for (self.insns[block.first..block.end]) |*insn| {
                const reads = readsOf(insn);
                for (int_args, 0..) |r, i| if (reads & regBit(r) != 0 and defined & regBit(r) == 0) {
                    used |= @as(u32, 1) << @intCast(i);
                };
                for (0..8) |j| {
                    const bit = regBit(xmm0 + @as(u8, @intCast(j)));
                    if (reads & bit != 0 and defined & bit == 0) used |= @as(u32, 1) << @intCast(14 + j);
                }
                if (insn.loc == .stack and !storesOnly(insn)) {
                    const offset = insn.loc.stack;
                    if (offset >= 8 and offset < 72 and @mod(offset, 8) == 0) {
                        const k: u3 = @intCast(@divTrunc(offset - 8, 8));
                        if (stack_written & (@as(u8, 1) << k) == 0) used |= @as(u32, 1) << (@as(u5, 6) + k);
                    }
                }
                if (insn.op == .call) {
                    var args: u32 = 0;
                    var top: usize = 0;
                    for (int_args, 0..) |r, i| if (written & regBit(r) != 0) {
                        top = i + 1;
                    };
                    for (int_args, 0..) |r, i| {
                        const passes = i < top or (insn.tail and defined & regBit(r) == 0);
                        if (!passes) continue;
                        args |= @as(u32, 1) << @intCast(i);
                        if (defined & regBit(r) == 0) used |= @as(u32, 1) << @intCast(i);
                    }
                    var xmm_top: usize = 0;
                    for (0..8) |j| if (written & regBit(xmm0 + @as(u8, @intCast(j))) != 0) {
                        xmm_top = j + 1;
                    };
                    for (0..xmm_top) |j| args |= @as(u32, 1) << @intCast(14 + j);
                    if (insn.sp) |sp| for (stores[0..store_count]) |offset| {
                        const relative = offset - sp;
                        if (relative >= 0 and relative < 64 and @mod(relative, 8) == 0) args |= @as(u32, 1) << @intCast(6 + @divTrunc(relative, 8));
                    };
                    insn.args = args;
                    written = 0;
                    store_count = 0;
                }
                const writes = writesOf(insn);
                defined |= writes;
                // A call's clobbers are not argument setup for the next call.
                if (insn.op != .call) written |= writes;
                const slot: ?i64 = if (insn.op == .push) insn.stack_slot else if (insn.loc == .stack and writesMemoryDst(insn)) insn.loc.stack else null;
                if (slot) |offset| {
                    if (store_count < stores.len) {
                        stores[store_count] = offset;
                        store_count += 1;
                    }
                    if (offset >= 8 and offset < 72 and @mod(offset, 8) == 0) stack_written |= @as(u8, 1) << @intCast(@divTrunc(offset - 8, 8));
                }
            }
        }
        self.params_used = used;
    }

    const Machine = struct {
        sp: ?i64 = 0,
        bp: ?i64 = null,
        ptr: [16]u64 = @splat(0),

        fn join(self: *Machine, other: *const Machine) bool {
            var changed = false;
            if (self.sp != null and !std.meta.eql(self.sp, other.sp)) {
                self.sp = null;
                changed = true;
            }
            if (self.bp != null and !std.meta.eql(self.bp, other.bp)) {
                self.bp = null;
                changed = true;
            }
            for (&self.ptr, other.ptr) |*mine, theirs| if (mine.* != 0 and mine.* != theirs) {
                mine.* = 0;
                changed = true;
            };
            return changed;
        }
    };

    /// Stack offsets and constant addresses at every instruction, so memory
    /// operands resolve to named stack slots and globals once.
    fn machinePass(self: *Func, arena: std.mem.Allocator) !void {
        const states = try arena.alloc(?Machine, self.blocks.len);
        @memset(states, null);
        states[0] = .{};
        var work: std.ArrayList(u32) = .empty;
        try work.append(arena, 0);
        var guard: usize = 0;
        while (work.pop()) |b| {
            guard += 1;
            if (guard > self.blocks.len * 8 + 64) break;
            var m = states[b].?;
            const block = self.blocks[b];
            for (self.insns[block.first..block.end]) |*insn| step(&m, insn);
            for (block.succ) |s| {
                if (states[s]) |*existing| {
                    if (existing.join(&m)) try work.append(arena, s);
                } else {
                    states[s] = m;
                    try work.append(arena, s);
                }
            }
        }
    }

    fn resolve(m: *const Machine, mem: Mem) Loc {
        if (mem.tls) return .none;
        if (mem.abs) |address| return .{ .global = address };
        if (mem.base == no_reg and mem.index == no_reg) return .{ .global = @bitCast(mem.disp) };
        if (mem.index == no_reg) {
            if (mem.base == rsp) if (m.sp) |sp| return .{ .stack = sp +% mem.disp };
            if (mem.base == rbp) if (m.bp) |bp| return .{ .stack = bp +% mem.disp };
            if (mem.base < 16 and m.ptr[mem.base] != 0) return .{ .global = m.ptr[mem.base] +% @as(u64, @bitCast(mem.disp)) };
        }
        return .{ .deref = .{ .base = mem.base, .index = mem.index } };
    }

    fn step(m: *Machine, insn: *Insn) void {
        insn.sp = m.sp;
        if (insn.memOperand()) insn.loc = resolve(m, insn.mem);
        const dst: u8 = if (insn.n != 0 and insn.ops[0].kind == .reg) insn.ops[0].reg else no_reg;
        const src = insn.ops[1];
        switch (insn.op) {
            .push => {
                insn.stack_slot = if (m.sp) |sp| sp - 8 else null;
                if (m.sp) |sp| m.sp = sp - 8;
                return;
            },
            .pop => {
                insn.stack_slot = m.sp;
                if (m.sp) |sp| m.sp = sp + 8;
                if (dst == rbp) m.bp = null;
                if (dst < 16) m.ptr[dst] = 0;
                return;
            },
            .leave => {
                m.sp = if (m.bp) |bp| bp + 8 else null;
                m.bp = null;
                return;
            },
            .call => {
                for (caller_saved) |r| m.ptr[r] = 0;
                return;
            },
            .xchg => {
                if (dst < 16 and src.kind == .reg and src.reg < 16) std.mem.swap(u64, &m.ptr[dst], &m.ptr[src.reg]) else if (dst < 16) {
                    m.ptr[dst] = 0;
                }
                if (src.kind == .reg and src.reg < 16 and dst >= 16) m.ptr[src.reg] = 0;
                if (dst == rsp or dst == rbp or src.reg == rsp or src.reg == rbp) {
                    m.sp = null;
                    m.bp = null;
                }
                return;
            },
            .muldiv, .widen_rdx => {
                m.ptr[0] = 0;
                m.ptr[2] = 0;
                return;
            },
            .lods => {
                m.ptr[0] = 0;
                return;
            },
            .syscall => {
                m.ptr[0] = 0;
                m.ptr[1] = 0;
                m.ptr[11] = 0;
                return;
            },
            .move, .cmove, .lea, .arith, .setcc => {},
            else => return,
        }
        if (dst == no_reg or dst >= 16) return;
        const imm: ?i64 = if (src.kind == .imm) @as(i64, @bitCast(src.imm)) else null;
        if (dst == rsp) {
            m.sp = blk: {
                const sp = m.sp orelse break :blk null;
                if (insn.op == .arith and insn.n == 2) {
                    if (imm) |value| switch (insn.alu) {
                        .add => break :blk sp +% value,
                        .sub => break :blk sp -% value,
                        else => {},
                    };
                }
                break :blk null;
            };
            if (insn.op == .move and src.kind == .reg and src.reg == rbp) m.sp = m.bp;
            if (insn.op == .lea and insn.loc == .stack) m.sp = insn.loc.stack;
            return;
        }
        if (dst == rbp) {
            m.bp = null;
            if (insn.op == .move and src.kind == .reg and src.reg == rsp) m.bp = m.sp;
            if (insn.op == .lea and insn.loc == .stack) m.bp = insn.loc.stack;
        }
        m.ptr[dst] = switch (insn.op) {
            .lea => if (insn.loc == .global) insn.loc.global else 0,
            .move => if (imm != null) src.imm else if (src.kind == .reg and src.reg < 16) m.ptr[src.reg] else 0,
            .arith => if (insn.n == 2 and imm != null and m.ptr[dst] != 0) switch (insn.alu) {
                .add => m.ptr[dst] +% src.imm,
                .sub => m.ptr[dst] -% src.imm,
                else => 0,
            } else 0,
            else => 0,
        };
    }
};

// ---- taint state ---------------------------------------------------------

const Slot = struct { key: u64, global: bool, flags: u8 };

const State = struct {
    regs: [32]u8 = @splat(0),
    slots: [max_slots]Slot = undefined,
    slot_count: u8 = 0,

    fn reg(self: *const State, r: u8) u8 {
        return if (r < 32) self.regs[r] else 0;
    }

    fn setReg(self: *State, r: u8, flags: u8) void {
        if (r < 32) self.regs[r] = flags;
    }

    fn get(self: *const State, global: bool, key: u64) u8 {
        for (self.slots[0..self.slot_count]) |slot| if (slot.global == global and slot.key == key) return slot.flags;
        return 0;
    }

    /// False when the table is full and the value was dropped.
    fn set(self: *State, global: bool, key: u64, flags: u8) bool {
        for (self.slots[0..self.slot_count], 0..) |*slot, i| {
            if (slot.global != global or slot.key != key) continue;
            if (flags == 0) {
                self.slots[i] = self.slots[self.slot_count - 1];
                self.slot_count -= 1;
            } else slot.flags = flags;
            return true;
        }
        if (flags == 0) return true;
        if (self.slot_count == max_slots) return false;
        self.slots[self.slot_count] = .{ .key = key, .global = global, .flags = flags };
        self.slot_count += 1;
        return true;
    }

    fn join(self: *State, other: *const State) struct { changed: bool, dropped: bool } {
        var changed = false;
        var dropped = false;
        for (&self.regs, other.regs) |*mine, theirs| {
            if (mine.* | theirs != mine.*) {
                mine.* |= theirs;
                changed = true;
            }
        }
        for (other.slots[0..other.slot_count]) |slot| {
            const mine = self.get(slot.global, slot.key);
            if (mine | slot.flags == mine) continue;
            if (!self.set(slot.global, slot.key, mine | slot.flags)) dropped = true else changed = true;
        }
        return .{ .changed = changed, .dropped = dropped };
    }
};

fn stackKey(offset: i64) u64 {
    return @bitCast(offset);
}

// ---- the tracer ----------------------------------------------------------

const FuncState = struct {
    entry: [param_count]u8 = @splat(0),
    /// Returned data that does not depend on the caller (into every caller).
    ret_seed: u8 = 0,
    /// Returned data derived from parameters (back to callers that passed it).
    ret_param: u8 = 0,
    queued: bool = false,
    decoded: enum(u8) { no, ok, failed } = .no,
    func: Func = undefined,
    param_callers: std.ArrayList(u32) = .empty,
};

const EdgeKey = struct { from: u32, to: u32, kind: EdgeKind, index: u8, backward: bool };
/// `backward`: data moving toward the seed (where it comes from), drawn on
/// the caller side; forward edges carry the seed onward.
const RawEdge = struct { from: u32, to: u32, site: u64, info: EdgeInfo, backward: bool };
const GlobalUse = struct { key: u64, function: u32 };

const BackKind = enum(u8) { ret, args, stores, local };
const BackItem = struct { kind: BackKind, function: u32, callee: u32 = 0, index: u8 = 0, lo: u64 = 0, hi: u64 = 0 };
const Want = struct { insn: u32, kind: enum(u8) { reg, slot, operand }, reg: u8 = 0, slot: i64 = 0 };

const Tracer = struct {
    arena: std.mem.Allocator,
    prog: *const Program,
    seed: Seed,
    range: Range = .{ .lo = 0, .hi = 0 },
    seed_node: u32 = no_node,
    center: u32 = 0,
    seed_label: []const u8 = "",
    funcs: []FuncState,
    queue: std.ArrayList(u32) = .empty,
    head: usize = 0,
    gfacts: std.AutoHashMapUnmanaged(u64, u8) = .empty,
    fwd_writers: std.ArrayList(GlobalUse) = .empty,
    fwd_readers: std.ArrayList(GlobalUse) = .empty,
    back_writers: std.ArrayList(GlobalUse) = .empty,
    back_consumers: std.ArrayList(GlobalUse) = .empty,
    edge_ids: std.AutoHashMapUnmanaged(EdgeKey, u32) = .empty,
    edges: std.ArrayList(RawEdge) = .empty,
    access: []u8,
    access_site: []u64,
    touch_site: []u64,
    back_seen: std.AutoHashMapUnmanaged(BackItem, void) = .empty,
    back_queue: std.ArrayList(BackItem) = .empty,
    analyses: usize = 0,
    /// Edges recorded now explain where the data comes from.
    backward_phase: bool = false,
    truncated: bool = false,
    /// Local seeds: the defining instruction and where it leaves the value.
    def_site: u64 = 0,
    def: Dest = .{ .reg = 0 },

    fn init(arena: std.mem.Allocator, prog: *const Program, seed: Seed) !Tracer {
        const nodes = prog.calls.nodeCount() + 1;
        const funcs = try arena.alloc(FuncState, prog.calls.function_count);
        @memset(funcs, .{});
        const access = try arena.alloc(u8, nodes);
        @memset(access, 0);
        const access_site = try arena.alloc(u64, nodes);
        @memset(access_site, 0);
        const touch_site = try arena.alloc(u64, nodes);
        @memset(touch_site, 0);
        return .{ .arena = arena, .prog = prog, .seed = seed, .funcs = funcs, .access = access, .access_site = access_site, .touch_site = touch_site };
    }

    fn functionCount(self: *const Tracer) usize {
        return self.prog.calls.function_count;
    }

    fn inSeed(self: *const Tracer, address: u64) bool {
        return address >= self.range.lo and address < self.range.hi;
    }

    fn enqueue(self: *Tracer, function: u32) !void {
        if (function >= self.funcs.len or self.funcs[function].queued) return;
        self.funcs[function].queued = true;
        try self.queue.append(self.arena, function);
    }

    fn enqueueAccessors(self: *Tracer, lo: u64, hi: u64, immediates: bool) !void {
        for (self.prog.refsIn(lo, hi)) |ref| {
            if (!immediates and ref.immediate) continue;
            try self.enqueue(ref.function);
        }
    }

    fn enqueueBack(self: *Tracer, item: BackItem) !void {
        if (item.function >= self.funcs.len) return;
        const entry = try self.back_seen.getOrPut(self.arena, item);
        if (entry.found_existing) return;
        try self.back_queue.append(self.arena, item);
    }

    fn func(self: *Tracer, function: u32) !?*Func {
        const state = &self.funcs[function];
        switch (state.decoded) {
            .ok => return &state.func,
            .failed => return null,
            .no => {},
        }
        const decoded = self.prog.decode(self.arena, function) catch |err| switch (err) {
            error.OutOfMemory => return err,
        };
        if (decoded) |value| {
            state.func = value;
            state.decoded = .ok;
            return &state.func;
        }
        state.decoded = .failed;
        self.truncated = true;
        return null;
    }

    fn note(self: *Tracer, node: u32, site: u64) void {
        if (node >= self.touch_site.len) return;
        if (self.touch_site[node] == 0 or site < self.touch_site[node]) self.touch_site[node] = site;
    }

    fn touch(self: *Tracer, node: u32, bits: u8, site: u64) void {
        if (node >= self.access.len) return;
        self.access[node] |= bits;
        if (bits & (access_read | access_write) != 0 and (self.access_site[node] == 0 or site < self.access_site[node])) self.access_site[node] = site;
        self.note(node, site);
    }

    fn addEdge(self: *Tracer, from: u32, to: u32, site: u64, info: EdgeInfo) !void {
        return self.addEdgeDir(from, to, site, info, self.backward_phase);
    }

    fn addEdgeDir(self: *Tracer, from: u32, to: u32, site: u64, info: EdgeInfo, toward_seed: bool) !void {
        if (from == no_node or to == no_node) return;
        const key = EdgeKey{ .from = from, .to = to, .kind = info.kind, .index = info.index, .backward = toward_seed };
        const entry = try self.edge_ids.getOrPut(self.arena, key);
        if (entry.found_existing) {
            const existing = &self.edges.items[entry.value_ptr.*];
            existing.info.weak = existing.info.weak and info.weak;
            if (site != 0 and (existing.site == 0 or site < existing.site)) existing.site = site;
            return;
        }
        if (self.edges.items.len >= max_edges) {
            _ = self.edge_ids.remove(key);
            self.truncated = true;
            return;
        }
        entry.value_ptr.* = @intCast(self.edges.items.len);
        try self.edges.append(self.arena, .{ .from = from, .to = to, .site = site, .info = info, .backward = toward_seed });
    }

    /// Reads and uses of the seed carry it onward; writes explain where its
    /// contents come from.
    fn seedEdge(self: *Tracer, kind: EdgeKind, function: u32, site: u64, into_function: bool) !void {
        if (self.seed_node == no_node) return;
        if (into_function)
            try self.addEdgeDir(self.seed_node, function, site, .{ .kind = kind }, false)
        else
            try self.addEdgeDir(function, self.seed_node, site, .{ .kind = kind }, true);
    }

    /// Adds `flags` to wherever the local seed's instruction leaves its value.
    fn markDef(self: *Tracer, s: *State, flags: u8) void {
        switch (self.def) {
            .reg => |r| s.setReg(r, s.reg(r) | flags),
            .slot => |slot| if (!s.set(false, stackKey(slot), s.get(false, stackKey(slot)) | flags)) {
                self.truncated = true;
            },
        }
    }

    // ---- seeds -----------------------------------------------------------

    fn start(self: *Tracer) !void {
        const calls = &self.prog.calls;
        switch (self.seed) {
            .memory => |memory| {
                self.range = self.prog.memoryRange(memory.address, memory.name) orelse return error.SeedNotFound;
                self.seed_node = @intCast(calls.nodeCount());
                self.center = self.seed_node;
                self.seed_label = if (memory.name.len != 0) memory.name else if (self.prog.labelAt(self.range.lo)) |label|
                    (if (label.lo == self.range.lo) label.name else "")
                else
                    "";
                if (self.seed_label.len == 0) self.seed_label = try std.fmt.allocPrint(self.arena, "0x{x}", .{self.range.lo});
                try self.enqueueAccessors(self.range.lo, self.range.hi, true);
                for (self.prog.refsIn(self.range.lo, self.range.hi)) |ref|
                    try self.enqueueBack(.{ .kind = .stores, .function = ref.function, .lo = self.range.lo, .hi = self.range.hi });
            },
            .param => |param| {
                if (param.function >= self.funcs.len or param.index >= param_count) return error.SeedNotFound;
                self.center = param.function;
                self.funcs[param.function].entry[param.index] |= V | SEED;
                try self.enqueue(param.function);
                for (calls.callers(param.function)) |caller|
                    try self.enqueueBack(.{ .kind = .args, .function = caller, .callee = param.function, .index = param.index });
            },
            .result => |node| {
                if (node >= calls.nodeCount()) return error.SeedNotFound;
                self.center = node;
                for (calls.callers(node)) |caller| try self.enqueue(caller);
                if (node < self.funcs.len) try self.enqueueBack(.{ .kind = .ret, .function = node });
            },
            .constant => |value| {
                self.seed_node = @intCast(calls.nodeCount());
                self.center = self.seed_node;
                self.seed_label = try std.fmt.allocPrint(self.arena, "0x{x}", .{value});
                for (self.prog.refsIn(value, value +| 1)) |ref| if (ref.immediate) try self.enqueue(ref.function);
            },
            .local => |local| {
                if (local.function >= self.funcs.len) return error.SeedNotFound;
                const f = try self.func(local.function) orelse return error.SeedNotFound;
                var i = f.insns.len;
                self.def = while (i > 0) {
                    i -= 1;
                    const insn = &f.insns[i];
                    if (insn.address < local.lo or insn.address > local.hi) continue;
                    if (defOf(insn)) |dest| break dest;
                } else return error.SeedNotFound;
                self.def_site = f.insns[i].address;
                self.center = local.function;
                try self.enqueue(local.function);
                try self.enqueueBack(.{ .kind = .local, .function = local.function });
            },
        }
    }

    // ---- forward ---------------------------------------------------------

    fn runForward(self: *Tracer) !void {
        while (self.head < self.queue.items.len) {
            const function = self.queue.items[self.head];
            self.head += 1;
            self.funcs[function].queued = false;
            if (self.analyses >= max_analyses) {
                self.truncated = true;
                return;
            }
            self.analyses += 1;
            try self.forward(function);
        }
    }

    fn forward(self: *Tracer, fid: u32) !void {
        const f = try self.func(fid) orelse return;
        const states = try self.arena.alloc(?State, f.blocks.len);
        defer self.arena.free(states);
        @memset(states, null);
        var entry = State{};
        const params = self.funcs[fid].entry;
        for (int_args, 0..) |r, i| entry.regs[r] = params[i];
        for (0..8) |k| _ = entry.set(false, stackKey(@intCast(8 + 8 * k)), params[6 + k]);
        for (0..8) |j| entry.regs[xmm0 + j] = params[14 + j];
        states[0] = entry;
        var work: std.ArrayList(u32) = .empty;
        defer work.deinit(self.arena);
        try work.append(self.arena, 0);
        var guard: usize = 0;
        while (work.pop()) |b| {
            guard += 1;
            if (guard > f.blocks.len * 64 + 256) {
                self.truncated = true;
                break;
            }
            var s = states[b].?;
            const block = f.blocks[b];
            for (f.insns[block.first..block.end]) |*insn| {
                try self.stepForward(fid, insn, &s);
                if (self.seed == .local and fid == self.seed.local.function and insn.address == self.def_site) {
                    self.markDef(&s, V | SEED);
                    self.note(fid, insn.address);
                }
            }
            for (block.succ) |succ| {
                if (states[succ]) |*existing| {
                    const joined = existing.join(&s);
                    if (joined.dropped) self.truncated = true;
                    if (joined.changed) try work.append(self.arena, succ);
                } else {
                    states[succ] = s;
                    try work.append(self.arena, succ);
                }
            }
        }
    }

    fn immFlags(self: *Tracer, fid: u32, insn: *const Insn, value: u64) !u8 {
        switch (self.seed) {
            .constant => |constant| if (value == constant) {
                self.touch(fid, access_read, insn.address);
                try self.seedEdge(.use, fid, insn.address, true);
                return V | SEED;
            },
            .memory => if (self.inSeed(value)) {
                self.note(fid, insn.address);
                try self.seedEdge(.use, fid, insn.address, true);
                return P | SEED;
            },
            else => {},
        }
        return 0;
    }

    fn load(self: *Tracer, fid: u32, insn: *const Insn, s: *State) !u8 {
        switch (insn.loc) {
            .none => return 0,
            .stack => |offset| return s.get(false, stackKey(offset)),
            .global => |address| {
                if (self.inSeed(address)) {
                    self.touch(fid, access_read, insn.address);
                    try self.seedEdge(.load, fid, insn.address, true);
                    return V | SEED;
                }
                const local = s.get(true, address);
                if (local != 0) return local;
                const key = self.prog.globalKey(address);
                const flags = self.gfacts.get(key) orelse return 0;
                try self.fwd_readers.append(self.arena, .{ .key = key, .function = fid });
                self.note(fid, insn.address);
                return flags;
            },
            .deref => |d| {
                const base = s.reg(d.base) | s.reg(d.index);
                if (base & P != 0) {
                    self.touch(fid, access_read, insn.address);
                    return V | (base & (color_bits | WEAK));
                }
                if (base & V != 0) {
                    self.touch(fid, access_read, insn.address);
                    return V | WEAK | (base & color_bits);
                }
                return 0;
            },
        }
    }

    fn store(self: *Tracer, fid: u32, insn: *const Insn, s: *State, flags: u8) !void {
        switch (insn.loc) {
            .none => {},
            .stack => |offset| if (!s.set(false, stackKey(offset), flags)) {
                self.truncated = true;
            },
            .global => |address| {
                if (self.inSeed(address)) {
                    self.touch(fid, access_write, insn.address);
                    try self.seedEdge(.store, fid, insn.address, false);
                    return;
                }
                if (!s.set(true, address, flags)) self.truncated = true;
                if (flags & live == 0) return;
                const key = self.prog.globalKey(address);
                try self.fwd_writers.append(self.arena, .{ .key = key, .function = fid });
                self.touch(fid, self.valueStore(), insn.address);
                const entry = try self.gfacts.getOrPut(self.arena, key);
                const add = (flags & data_bits) | SEED;
                const old: u8 = if (entry.found_existing) entry.value_ptr.* else 0;
                if (old | add != old) {
                    entry.value_ptr.* = old | add;
                    const range = self.prog.memoryRange(key, "") orelse Range{ .lo = key, .hi = key + 1 };
                    try self.enqueueAccessors(range.lo, range.hi, false);
                }
            },
            .deref => |d| {
                const base = s.reg(d.base) | s.reg(d.index);
                if (base & P != 0) {
                    self.touch(fid, access_write, insn.address);
                    if (self.seed == .memory) try self.seedEdge(.store, fid, insn.address, false);
                } else if (base & V != 0) {
                    self.touch(fid, access_write, insn.address);
                } else if (flags & live != 0) {
                    self.touch(fid, access_escape | self.valueStore(), insn.address);
                }
            },
        }
    }

    fn read(self: *Tracer, fid: u32, insn: *const Insn, s: *State, i: usize) !u8 {
        const operand = insn.ops[i];
        return switch (operand.kind) {
            .none => 0,
            .reg => s.reg(operand.reg),
            .imm => try self.immFlags(fid, insn, operand.imm),
            .mem => try self.load(fid, insn, s),
        };
    }

    fn write(self: *Tracer, fid: u32, insn: *const Insn, s: *State, i: usize, flags: u8) !void {
        const operand = insn.ops[i];
        switch (operand.kind) {
            .reg => s.setReg(operand.reg, flags),
            .mem => try self.store(fid, insn, s, flags),
            else => {},
        }
    }

    fn consume(self: *Tracer, fid: u32, insn: *const Insn, flags: u8) void {
        if (flags & V != 0) self.touch(fid, access_read, insn.address);
    }

    fn loadVia(self: *Tracer, fid: u32, insn: *const Insn, base: u8) u8 {
        if (base & live == 0) return 0;
        self.touch(fid, access_read, insn.address);
        return V | (base & color_bits) | (if (base & P != 0) base & WEAK else WEAK);
    }

    fn storeVia(self: *Tracer, fid: u32, insn: *const Insn, base: u8, flags: u8) !void {
        if (base & P != 0) {
            self.touch(fid, access_write, insn.address);
            if (self.seed == .memory) try self.seedEdge(.store, fid, insn.address, false);
        } else if (base & V != 0) {
            self.touch(fid, access_write, insn.address);
        } else if (flags & live != 0) {
            self.touch(fid, access_escape | self.valueStore(), insn.address);
        }
    }

    /// Value seeds: persisting the value outside the frame counts as a write.
    fn valueStore(self: *const Tracer) u8 {
        return if (self.seed == .memory) 0 else access_write;
    }

    fn stepForward(self: *Tracer, fid: u32, insn: *const Insn, s: *State) !void {
        switch (insn.op) {
            .move => try self.write(fid, insn, s, 0, try self.read(fid, insn, s, 1)),
            .cmove => try self.write(fid, insn, s, 0, try self.read(fid, insn, s, 0) | try self.read(fid, insn, s, 1)),
            .lea => {
                const flags: u8 = switch (insn.loc) {
                    .global => |address| if (self.inSeed(address)) blk: {
                        self.note(fid, insn.address);
                        try self.seedEdge(.use, fid, insn.address, true);
                        break :blk P | SEED;
                    } else 0,
                    .deref => |d| s.reg(d.base) | s.reg(d.index),
                    else => 0,
                };
                try self.write(fid, insn, s, 0, flags);
            },
            .compare => self.consume(fid, insn, try self.read(fid, insn, s, 0) | try self.read(fid, insn, s, 1)),
            .arith => {
                if (insn.clears) return self.write(fid, insn, s, 0, 0);
                const flags: u8 = switch (insn.n) {
                    0 => return,
                    1 => try self.read(fid, insn, s, 0),
                    2 => try self.read(fid, insn, s, 0) | try self.read(fid, insn, s, 1),
                    else => try self.read(fid, insn, s, 1) | try self.read(fid, insn, s, 2),
                };
                self.consume(fid, insn, flags);
                // `add [g], 1`: updating a global in place with untraced data
                // hands nothing new to its readers; it stays a read (and a
                // write when g is the seed).
                if (insn.n == 2 and insn.ops[0].kind == .mem and insn.loc == .global and !self.inSeed(insn.loc.global)) {
                    const other: u8 = switch (insn.ops[1].kind) {
                        .reg => s.reg(insn.ops[1].reg),
                        .imm => if (self.seed == .constant and insn.ops[1].imm == self.seed.constant) V else 0,
                        else => 0,
                    };
                    if (other & live == 0) {
                        if (!s.set(true, insn.loc.global, flags)) self.truncated = true;
                        return;
                    }
                }
                try self.write(fid, insn, s, 0, flags);
            },
            .push => {
                const flags = try self.read(fid, insn, s, 0);
                if (insn.stack_slot) |slot| if (!s.set(false, stackKey(slot), flags)) {
                    self.truncated = true;
                };
            },
            .pop => try self.write(fid, insn, s, 0, if (insn.stack_slot) |slot| s.get(false, stackKey(slot)) else 0),
            .xchg => {
                const a = try self.read(fid, insn, s, 0);
                const b = try self.read(fid, insn, s, 1);
                try self.write(fid, insn, s, 0, b);
                try self.write(fid, insn, s, 1, a);
            },
            .muldiv => {
                const flags = s.regs[0] | s.regs[2] | try self.read(fid, insn, s, 0);
                self.consume(fid, insn, flags);
                s.regs[0] = flags;
                s.regs[2] = flags;
            },
            .widen_rdx => s.regs[2] = s.regs[0],
            .setcc => try self.write(fid, insn, s, 0, 0),
            .movs => try self.storeVia(fid, insn, s.regs[7], self.loadVia(fid, insn, s.regs[6])),
            .stos => try self.storeVia(fid, insn, s.regs[7], s.regs[0]),
            .lods => s.regs[0] = self.loadVia(fid, insn, s.regs[6]),
            .scas => self.consume(fid, insn, s.regs[0] | self.loadVia(fid, insn, s.regs[7])),
            .syscall => {
                var any: u8 = s.regs[0];
                for ([_]u8{ 7, 6, 2, 10, 8, 9 }) |r| any |= s.regs[r];
                if (any & live != 0) self.touch(fid, access_escape, insn.address);
                s.regs[0] = 0;
                s.regs[1] = 0;
                s.regs[11] = 0;
            },
            .call => try self.forwardCall(fid, insn, s),
            .ret => try self.forwardReturn(fid, s),
            .leave, .nop, .jump, .jcc, .ijump => {},
        }
    }

    fn forwardCall(self: *Tracer, fid: u32, insn: *const Insn, s: *State) !void {
        var args: [param_count]u8 = @splat(0);
        for (int_args, 0..) |r, i| args[i] = s.regs[r];
        if (insn.sp) |sp| for (0..8) |k| {
            args[6 + k] = s.get(false, stackKey(sp + @as(i64, @intCast(8 * k))));
        };
        for (0..8) |j| args[14 + j] = s.regs[xmm0 + j];
        // Only what the call really passes: the callee's read parameters
        // when its code is here, else the argument registers set up for it.
        var passed = insn.args;
        if (insn.callee < self.funcs.len) if (try self.func(insn.callee)) |callee_func| {
            passed = callee_func.params_used;
        };
        for (&args, 0..) |*flags, i| if (passed & (@as(u32, 1) << @intCast(i)) == 0) {
            flags.* = 0;
        };
        var any: u8 = 0;
        for (args) |flags| {
            if (flags & live != 0) any |= flags;
        }
        var result: u8 = 0;
        const callee = insn.callee;
        if (callee == no_node) {
            if (any != 0) self.touch(fid, access_indirect, insn.address);
        } else {
            if (self.seed == .result and self.seed.result == callee) {
                result |= V | SEED;
                try self.addEdge(callee, fid, insn.address, .{ .kind = .ret });
                self.note(fid, insn.address);
            }
            if (any != 0) {
                self.note(fid, insn.address);
                for (args, 0..) |flags, i| {
                    if (flags & live == 0) continue;
                    try self.addEdge(fid, callee, insn.address, .{ .kind = .arg, .index = @intCast(i), .weak = flags & WEAK != 0 });
                }
            }
            if (callee < self.funcs.len) {
                const target = &self.funcs[callee];
                if (any != 0) {
                    var grew = false;
                    for (args, 0..) |flags, i| {
                        if (flags & live == 0) continue;
                        const add = (flags & data_bits) | FROM_PARAM;
                        if (target.entry[i] | add != target.entry[i]) {
                            target.entry[i] |= add;
                            grew = true;
                        }
                    }
                    if (grew) try self.enqueue(callee);
                    if (std.mem.indexOfScalar(u32, target.param_callers.items, fid) == null)
                        try target.param_callers.append(self.arena, fid);
                }
                var returned: u8 = 0;
                if (target.ret_seed != 0) returned |= target.ret_seed | SEED;
                if (any != 0 and target.ret_param != 0) returned |= target.ret_param | (any & color_bits);
                if (returned & live != 0) {
                    result |= returned;
                    try self.addEdge(callee, fid, insn.address, .{ .kind = .ret, .weak = returned & WEAK != 0 });
                }
            } else if (any != 0) {
                // shortcut: imports return data derived from traced arguments (weak); no per-libc model yet.
                result |= (any & (data_bits | color_bits)) | WEAK;
            }
        }
        for (caller_saved) |r| s.regs[r] = 0;
        for (xmm0..32) |r| s.regs[r] = 0;
        s.regs[0] = result;
        if (insn.tail) try self.forwardReturn(fid, s);
    }

    fn forwardReturn(self: *Tracer, fid: u32, s: *const State) !void {
        const value = s.regs[0];
        if (value & live == 0) return;
        const state = &self.funcs[fid];
        const add = value & data_bits;
        if (value & SEED != 0 and state.ret_seed | add != state.ret_seed) {
            state.ret_seed |= add;
            for (self.prog.calls.callers(fid)) |caller| try self.enqueue(caller);
        }
        if (value & FROM_PARAM != 0 and state.ret_param | add != state.ret_param) {
            state.ret_param |= add;
            for (state.param_callers.items) |caller| try self.enqueue(caller);
        }
    }

    // ---- backward --------------------------------------------------------

    fn runBackward(self: *Tracer) !void {
        self.backward_phase = true;
        var head: usize = 0;
        while (head < self.back_queue.items.len) : (head += 1) {
            if (self.analyses >= max_analyses) {
                self.truncated = true;
                return;
            }
            self.analyses += 1;
            try self.backward(self.back_queue.items[head]);
        }
    }

    fn backward(self: *Tracer, item: BackItem) !void {
        const fid = item.function;
        const f = try self.func(fid) orelse return;
        var wants: std.ArrayList(Want) = .empty;
        defer wants.deinit(self.arena);
        for (f.insns, 0..) |*insn, i| {
            const at: u32 = @intCast(i);
            switch (item.kind) {
                .ret => {
                    if (insn.op == .ret) try wants.append(self.arena, .{ .insn = at, .kind = .reg, .reg = 0 });
                    if (insn.op == .call and insn.tail) try self.originReturn(fid, insn, 0);
                },
                .args => if (insn.op == .call and insn.callee == item.callee) {
                    try self.addEdge(fid, item.callee, insn.address, .{ .kind = .arg, .index = item.index });
                    self.note(fid, insn.address);
                    if (item.index < 6) {
                        try wants.append(self.arena, .{ .insn = at, .kind = .reg, .reg = int_args[item.index] });
                    } else if (item.index < 14) {
                        if (insn.sp) |sp| try wants.append(self.arena, .{ .insn = at, .kind = .slot, .slot = sp + 8 * @as(i64, item.index - 6) });
                    } else try wants.append(self.arena, .{ .insn = at, .kind = .reg, .reg = xmm0 + item.index - 14 });
                },
                .stores => if (writesMemoryDst(insn) and insn.loc == .global and insn.loc.global >= item.lo and insn.loc.global < item.hi) {
                    if (self.seed_node == no_node or !self.inSeed(insn.loc.global)) try self.back_writers.append(self.arena, .{ .key = item.lo, .function = fid });
                    self.note(fid, insn.address);
                    if (insn.n >= 2) try wants.append(self.arena, .{ .insn = at, .kind = .operand });
                },
                // Wanted at the defining instruction itself, during the walk.
                .local => {},
            }
        }
        if (wants.items.len == 0 and item.kind != .local) return;

        const states = try self.arena.alloc(?State, f.blocks.len);
        defer self.arena.free(states);
        @memset(states, null);
        var work: std.ArrayList(u32) = .empty;
        defer work.deinit(self.arena);
        var b = f.blocks.len;
        while (b > 0) {
            b -= 1;
            try work.append(self.arena, @intCast(b));
        }
        var guard: usize = 0;
        while (work.pop()) |block_index| {
            guard += 1;
            if (guard > f.blocks.len * 64 + 256) {
                self.truncated = true;
                break;
            }
            const block = f.blocks[block_index];
            var s = State{};
            for (block.succ) |succ| if (states[succ]) |*next| {
                if (s.join(next).dropped) self.truncated = true;
            };
            var i = block.end;
            while (i > block.first) {
                i -= 1;
                const insn = &f.insns[i];
                if (item.kind == .local and insn.address == self.def_site) self.markDef(&s, V);
                try self.stepBackward(fid, insn, &s);
                for (wants.items) |want| {
                    if (want.insn != i) continue;
                    switch (want.kind) {
                        .reg => s.setReg(want.reg, s.reg(want.reg) | V),
                        .slot => if (!s.set(false, stackKey(want.slot), s.get(false, stackKey(want.slot)) | V)) {
                            self.truncated = true;
                        },
                        .operand => try self.wantSource(fid, insn, &s, 1, V),
                    }
                }
            }
            if (states[block_index]) |*existing| {
                const joined = existing.join(&s);
                if (joined.dropped) self.truncated = true;
                if (!joined.changed) continue;
            } else states[block_index] = s;
            for (block.pred) |pred| try work.append(self.arena, pred);
        }
        // Wanted parameters at the entry come from every caller.
        const entry = states[0] orelse return;
        for (0..param_count) |p| {
            const flags = if (p < 6)
                entry.regs[int_args[p]]
            else if (p < 14)
                entry.get(false, stackKey(@intCast(8 + 8 * (p - 6))))
            else
                entry.regs[xmm0 + p - 14];
            if (flags == 0) continue;
            for (self.prog.calls.callers(fid)) |caller|
                try self.enqueueBack(.{ .kind = .args, .function = caller, .callee = fid, .index = @intCast(p) });
        }
    }

    fn originReturn(self: *Tracer, fid: u32, insn: *const Insn, flags: u8) !void {
        const callee = insn.callee;
        if (callee == no_node) {
            self.touch(fid, access_indirect, insn.address);
            return;
        }
        try self.addEdge(callee, fid, insn.address, .{ .kind = .ret, .weak = flags & WEAK != 0 });
        self.note(fid, insn.address);
        if (callee < self.funcs.len) try self.enqueueBack(.{ .kind = .ret, .function = callee });
    }

    fn wanted(insn: *const Insn, s: *const State, i: usize) u8 {
        const operand = insn.ops[i];
        return switch (operand.kind) {
            .reg => s.reg(operand.reg),
            .mem => switch (insn.loc) {
                .stack => |offset| s.get(false, stackKey(offset)),
                .global => |address| s.get(true, address),
                else => 0,
            },
            else => 0,
        };
    }

    fn unwant(self: *Tracer, insn: *const Insn, s: *State, i: usize) void {
        const operand = insn.ops[i];
        switch (operand.kind) {
            .reg => s.setReg(operand.reg, 0),
            .mem => switch (insn.loc) {
                .stack => |offset| _ = s.set(false, stackKey(offset), 0),
                .global => |address| _ = s.set(true, address, 0),
                else => {},
            },
            else => {},
        }
        _ = self;
    }

    fn wantSource(self: *Tracer, fid: u32, insn: *const Insn, s: *State, i: usize, flags: u8) !void {
        const operand = insn.ops[i];
        switch (operand.kind) {
            .reg => if (operand.reg != rsp) s.setReg(operand.reg, s.reg(operand.reg) | flags),
            .mem => switch (insn.loc) {
                .stack => |offset| if (!s.set(false, stackKey(offset), s.get(false, stackKey(offset)) | flags)) {
                    self.truncated = true;
                },
                .global => |address| {
                    if (self.seed_node != no_node and self.inSeed(address)) return;
                    const key = self.prog.globalKey(address);
                    try self.back_consumers.append(self.arena, .{ .key = key, .function = fid });
                    self.note(fid, insn.address);
                    const range = self.prog.memoryRange(key, "") orelse Range{ .lo = key, .hi = key + 1 };
                    for (self.prog.refsIn(range.lo, range.hi)) |ref| {
                        if (ref.immediate) continue;
                        try self.enqueueBack(.{ .kind = .stores, .function = ref.function, .lo = range.lo, .hi = range.hi });
                    }
                },
                .deref => self.touch(fid, access_escape, insn.address),
                .none => {},
            },
            else => {},
        }
    }

    fn stepBackward(self: *Tracer, fid: u32, insn: *const Insn, s: *State) !void {
        switch (insn.op) {
            .move => {
                const flags = wanted(insn, s, 0);
                if (flags == 0) return;
                self.unwant(insn, s, 0);
                try self.wantSource(fid, insn, s, 1, flags);
            },
            .cmove => {
                const flags = wanted(insn, s, 0);
                if (flags != 0) try self.wantSource(fid, insn, s, 1, flags);
            },
            .lea => {
                const flags = wanted(insn, s, 0);
                if (flags == 0) return;
                self.unwant(insn, s, 0);
                if (insn.loc == .deref) {
                    const d = insn.loc.deref;
                    if (d.base != rsp) s.setReg(d.base, s.reg(d.base) | flags | WEAK);
                    s.setReg(d.index, s.reg(d.index) | flags | WEAK);
                }
            },
            .arith => {
                if (insn.clears) return self.unwant(insn, s, 0);
                const flags = wanted(insn, s, 0);
                if (flags == 0) return;
                switch (insn.n) {
                    0, 1 => {},
                    2 => try self.wantSource(fid, insn, s, 1, flags),
                    else => {
                        self.unwant(insn, s, 0);
                        try self.wantSource(fid, insn, s, 1, flags);
                        try self.wantSource(fid, insn, s, 2, flags);
                    },
                }
            },
            .push => if (insn.stack_slot) |slot| {
                const flags = s.get(false, stackKey(slot));
                if (flags == 0) return;
                _ = s.set(false, stackKey(slot), 0);
                try self.wantSource(fid, insn, s, 0, flags);
            },
            .pop => {
                const flags = wanted(insn, s, 0);
                if (flags == 0) return;
                self.unwant(insn, s, 0);
                if (insn.stack_slot) |slot| if (!s.set(false, stackKey(slot), flags)) {
                    self.truncated = true;
                };
            },
            .xchg => {
                const a = wanted(insn, s, 0);
                const b = wanted(insn, s, 1);
                self.unwant(insn, s, 0);
                self.unwant(insn, s, 1);
                if (a != 0) try self.wantSource(fid, insn, s, 1, a);
                if (b != 0) try self.wantSource(fid, insn, s, 0, b);
            },
            .muldiv => {
                const flags = s.regs[0] | s.regs[2];
                if (flags == 0) return;
                s.regs[0] |= flags;
                s.regs[2] |= flags;
                try self.wantSource(fid, insn, s, 0, flags);
            },
            .widen_rdx => if (s.regs[2] != 0) {
                s.regs[0] |= s.regs[2];
                s.regs[2] = 0;
            },
            .setcc => self.unwant(insn, s, 0),
            .lods => if (s.regs[0] != 0) {
                s.regs[0] = 0;
                self.touch(fid, access_escape, insn.address);
            },
            .call => {
                const flags = s.regs[0];
                for (caller_saved) |r| s.regs[r] = 0;
                for (xmm0..32) |r| s.regs[r] = 0;
                if (flags != 0 and !insn.tail) try self.originReturn(fid, insn, flags);
            },
            .syscall => {
                s.regs[0] = 0;
                s.regs[1] = 0;
                s.regs[11] = 0;
            },
            .compare, .leave, .ret, .nop, .jump, .jcc, .ijump, .movs, .stos, .scas => {},
        }
    }

    // ---- globals and the result ------------------------------------------

    fn useLess(_: void, a: GlobalUse, b: GlobalUse) bool {
        if (a.key != b.key) return a.key < b.key;
        return a.function < b.function;
    }

    /// Writers of a global hand the data to every function that read it.
    fn pairGlobals(self: *Tracer, writers: []GlobalUse, readers: []GlobalUse) !void {
        std.mem.sort(GlobalUse, writers, {}, useLess);
        std.mem.sort(GlobalUse, readers, {}, useLess);
        var r: usize = 0;
        var w: usize = 0;
        while (w < writers.len) {
            const key = writers[w].key;
            var w_end = w;
            while (w_end < writers.len and writers[w_end].key == key) : (w_end += 1) {}
            while (r < readers.len and readers[r].key < key) : (r += 1) {}
            var r_end = r;
            while (r_end < readers.len and readers[r_end].key == key) : (r_end += 1) {}
            for (writers[w..w_end], 0..) |writer, i| {
                if (i > 0 and writers[w + i - 1].function == writer.function) continue;
                for (readers[r..r_end], 0..) |reader, j| {
                    if (j > 0 and readers[r + j - 1].function == reader.function) continue;
                    if (reader.function == writer.function) continue;
                    try self.addEdge(writer.function, reader.function, 0, .{ .kind = .global, .address = key });
                }
            }
            w = w_end;
        }
    }

    fn linkGlobals(self: *Tracer) !void {
        self.backward_phase = false;
        try self.pairGlobals(self.fwd_writers.items, self.fwd_readers.items);
        self.backward_phase = true;
        try self.pairGlobals(self.back_writers.items, self.back_consumers.items);
    }

    fn edgeByFrom(_: void, a: RawEdge, b: RawEdge) bool {
        if (a.from != b.from) return a.from < b.from;
        if (a.to != b.to) return a.to < b.to;
        return a.site < b.site;
    }

    fn edgeByTo(_: void, a: RawEdge, b: RawEdge) bool {
        if (a.to != b.to) return a.to < b.to;
        if (a.from != b.from) return a.from < b.from;
        return a.site < b.site;
    }

    /// One edge per (from, to), in CSR order: a direct transfer wins over a
    /// hop through a global (which has no site), solid if any was.
    fn mergeEdges(list: []RawEdge, comptime by_to: bool) []RawEdge {
        std.mem.sort(RawEdge, list, {}, if (by_to) edgeByTo else edgeByFrom);
        var unique: usize = 0;
        for (list) |edge| {
            if (unique != 0 and list[unique - 1].from == edge.from and list[unique - 1].to == edge.to) {
                const kept = &list[unique - 1];
                const weak = kept.info.weak and edge.info.weak;
                if (kept.info.kind == .global and edge.info.kind != .global) kept.* = edge;
                kept.info.weak = weak;
                continue;
            }
            list[unique] = edge;
            unique += 1;
        }
        return list[0..unique];
    }

    fn plainEdges(arena: std.mem.Allocator, list: []const RawEdge) ![]callgraph.Edge {
        const plain = try arena.alloc(callgraph.Edge, list.len);
        for (list, plain) |edge, *out| out.* = .{ .from = edge.from, .to = edge.to, .site = edge.site };
        return plain;
    }

    fn finish(self: *Tracer, gpa: std.mem.Allocator) !Trace {
        const calls = &self.prog.calls;
        const extra: usize = @intFromBool(self.seed_node != no_node);
        const node_count = calls.nodeCount() + extra;

        var externals = try gpa.alloc([]u8, calls.externals.len + extra);
        var made: usize = 0;
        errdefer {
            for (externals[0..made]) |name| gpa.free(name);
            gpa.free(externals);
        }
        for (calls.externals) |name| {
            externals[made] = try gpa.dupe(u8, name);
            made += 1;
        }
        if (extra != 0) {
            externals[made] = try gpa.dupe(u8, self.seed_label);
            made += 1;
        }

        var forward_list: std.ArrayList(RawEdge) = .empty;
        var backward_list: std.ArrayList(RawEdge) = .empty;
        for (self.edges.items) |edge| try (if (edge.backward) &backward_list else &forward_list).append(self.arena, edge);
        const onward = mergeEdges(forward_list.items, false);
        const inward = mergeEdges(backward_list.items, true);

        var result = Trace{ .flow = .{ .center = self.center, .analyzed = self.analyses, .truncated = self.truncated } };
        result.graph = try callgraph.fromDirected(gpa, calls.function_count, externals, try plainEdges(self.arena, onward), try plainEdges(self.arena, inward), self.truncated);
        // The graph owns the names now.
        externals = &.{};
        made = 0;
        errdefer result.deinit(gpa);
        const flow = &result.flow;
        flow.info = try gpa.alloc(EdgeInfo, onward.len);
        for (onward, flow.info) |edge, *info| info.* = edge.info;
        flow.info_in = try gpa.alloc(EdgeInfo, inward.len);
        for (inward, flow.info_in) |edge, *info| info.* = edge.info;
        flow.access = try gpa.alloc(u8, node_count);
        @memcpy(flow.access, self.access[0..node_count]);
        flow.site = try gpa.alloc(u64, node_count);
        for (flow.site, 0..) |*site, node| site.* = if (self.access_site[node] != 0) self.access_site[node] else self.touch_site[node];
        if (self.seed_node != no_node) flow.seed_node = self.seed_node;

        var globals: std.ArrayList(Named) = .empty;
        defer {
            for (globals.items) |entry| gpa.free(entry.name);
            globals.deinit(gpa);
        }
        for ([2][]const RawEdge{ onward, inward }) |list| for (list) |edge| {
            if (edge.info.kind != .global) continue;
            const address = edge.info.address;
            var seen = false;
            for (globals.items) |entry| seen = seen or entry.address == address;
            if (seen) continue;
            const label = self.prog.labelAt(address) orelse continue;
            const name = if (label.lo == address)
                try gpa.dupe(u8, label.name)
            else
                try std.fmt.allocPrint(gpa, "{s}+0x{x}", .{ label.name, address - label.lo });
            globals.append(gpa, .{ .address = address, .name = name }) catch |err| {
                gpa.free(name);
                return err;
            };
        };
        flow.globals = try globals.toOwnedSlice(gpa);
        return result;
    }
};

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

/// A small hand-written image in objdump's Intel layout:
///   get_config()  returns the global `config`
///   bump()        config += 1 through a pointer it computes itself
///   store(v)      config = v
///   twice(x)      returns x + x
///   consume(p)    reads *(p + 8)
///   caller()      store(twice(get_config())); spills through the stack; consume(&config)
///   logger(s)     puts(s) — an import
///   magic()       compares against 0x1337
const sample =
    \\
    \\sample:     file format elf64-x86-64
    \\
    \\Disassembly of section .text:
    \\
    \\0000000000001000 <get_config>:
    \\    1000: mov    eax,DWORD PTR [rip+0x3000]        # 4000 <config>
    \\    1006: ret
    \\
    \\0000000000001010 <bump>:
    \\    1010: lea    rcx,[rip+0x2fe9]        # 4000 <config>
    \\    1017: add    DWORD PTR [rcx],0x1
    \\    101a: ret
    \\
    \\0000000000001020 <store>:
    \\    1020: mov    DWORD PTR [rip+0x2fda],edi        # 4000 <config>
    \\    1026: ret
    \\
    \\0000000000001030 <twice>:
    \\    1030: lea    eax,[rdi+rdi*1]
    \\    1033: ret
    \\
    \\0000000000001040 <consume>:
    \\    1040: mov    eax,DWORD PTR [rdi+0x8]
    \\    1043: ret
    \\
    \\0000000000001050 <caller>:
    \\    1050: push   rbp
    \\    1051: mov    rbp,rsp
    \\    1054: sub    rsp,0x10
    \\    1058: call   1000 <get_config>
    \\    105d: mov    DWORD PTR [rbp-0x4],eax
    \\    1060: mov    edi,0x5
    \\    1065: mov    edi,DWORD PTR [rbp-0x4]
    \\    1068: call   1030 <twice>
    \\    106d: mov    edi,eax
    \\    106f: call   1020 <store>
    \\    1074: lea    rdi,[rip+0x2f85]        # 4000 <config>
    \\    107b: call   1040 <consume>
    \\    1080: leave
    \\    1081: ret
    \\
    \\0000000000001090 <logger>:
    \\    1090: mov    rsi,rdi
    \\    1093: mov    edi,0x1
    \\    1098: call   2000 <puts@plt>
    \\    109d: ret
    \\
    \\00000000000010a0 <magic>:
    \\    10a0: cmp    edi,0x1337
    \\    10a6: sete   al
    \\    10a9: ret
    \\
    \\00000000000010b0 <reset>:
    \\    10b0: lea    rcx,[rip+0x2f49]        # 4000 <config>
    \\    10b7: mov    DWORD PTR [rcx],0x0
    \\    10bd: test   edi,edi
    \\    10bf: jne    10c6 <reset+0x16>
    \\    10c1: call   2010 <abort@plt>
    \\    10c6: ret
    \\
;

const sample_spans = [_]callgraph.Span{
    .{ .address = 0x1000, .size = 0x7 }, // 0 get_config
    .{ .address = 0x1010, .size = 0xb }, // 1 bump
    .{ .address = 0x1020, .size = 0x7 }, // 2 store
    .{ .address = 0x1030, .size = 0x4 }, // 3 twice
    .{ .address = 0x1040, .size = 0x4 }, // 4 consume
    .{ .address = 0x1050, .size = 0x32 }, // 5 caller
    .{ .address = 0x1090, .size = 0xe }, // 6 logger
    .{ .address = 0x10a0, .size = 0xa }, // 7 magic
    .{ .address = 0x10b0, .size = 0x17 }, // 8 reset
};

fn sampleProgram() !Program {
    const text = try testing.allocator.dupe(u8, sample);
    errdefer testing.allocator.free(text);
    const spans = try testing.allocator.dupe(callgraph.Span, &sample_spans);
    errdefer testing.allocator.free(spans);
    return Program.init(testing.allocator, text, spans);
}

test "operands resolve registers, stack slots, rip-relative globals and immediates" {
    var mem = Mem{};
    try testing.expectEqual(OperandKind.mem, parseOperand("DWORD PTR [rbp-0x18]", null, &mem).kind);
    try testing.expectEqual(rbp, mem.base);
    try testing.expectEqual(@as(i64, -0x18), mem.disp);
    mem = .{};
    _ = parseOperand("QWORD PTR [rip+0x2ed2]", 0x4018, &mem);
    try testing.expectEqual(@as(?u64, 0x4018), mem.abs);
    mem = .{};
    _ = parseOperand("BYTE PTR [rax+rbx*4+0x10]", null, &mem);
    try testing.expectEqual(@as(u8, 0), mem.base);
    try testing.expectEqual(@as(u8, 3), mem.index);
    mem = .{};
    _ = parseOperand("QWORD PTR fs:0x28", null, &mem);
    try testing.expect(mem.tls);
    try testing.expectEqual(@as(u8, 9), parseOperand("r9d", null, &mem).reg);
    try testing.expectEqual(xmm0 + 15, parseOperand("ymm15", null, &mem).reg);
    try testing.expectEqual(@as(u64, 0x1337), parseOperand("0x1337", null, &mem).imm);
}

test "a global seed separates readers, writers and the paths the value takes" {
    var program = try sampleProgram();
    defer program.deinit(testing.allocator);
    var trace = try program.trace(testing.allocator, .{ .memory = .{ .address = 0x4000 } });
    defer trace.deinit(testing.allocator);
    const flow = trace.flow;
    const seed = flow.seed_node.?;
    try testing.expectEqual(seed, flow.center);
    try testing.expectEqualStrings("config", trace.graph.externalName(seed));
    // Readers above the seed, writers below it.
    try testing.expectEqual(EdgeKind.load, trace.edge(seed, 0).?.kind);
    try testing.expect(trace.edge(2, seed) != null);
    try testing.expect(trace.edge(1, seed) != null);
    try testing.expectEqual(access_read, flow.access[0]);
    try testing.expectEqual(access_write, flow.access[2]);
    try testing.expectEqual(access_read | access_write, flow.access[1]);
    // get_config → caller (ret) → twice (arg1, through a stack spill) →
    // caller (ret) → store (arg1), which writes the seed.
    try testing.expectEqual(EdgeKind.ret, trace.edge(0, 5).?.kind);
    try testing.expectEqual(EdgeKind.arg, trace.edge(5, 3).?.kind);
    try testing.expectEqual(EdgeKind.ret, trace.edge(3, 5).?.kind);
    try testing.expectEqual(@as(u8, 0), trace.edge(5, 2).?.index);
    // The address passed to consume: it reads through it.
    try testing.expect(trace.edge(5, 4) != null);
    try testing.expectEqual(access_read, flow.access[4] & access_read);
    // Unrelated functions stay out.
    try testing.expectEqual(@as(usize, 0), trace.graph.callers(6).len + trace.graph.callees(6).len);
}

test "a parameter seed follows calls into imports and finds callers below" {
    var program = try sampleProgram();
    defer program.deinit(testing.allocator);
    var trace = try program.trace(testing.allocator, .{ .param = .{ .function = 6, .index = 0 } });
    defer trace.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 6), trace.flow.center);
    const puts = program.externalNode("puts").?;
    const info = trace.edge(6, puts).?;
    try testing.expectEqual(EdgeKind.arg, info.kind);
    try testing.expectEqual(@as(u8, 1), info.index); // moved into rsi
    // twice(x): x comes from caller's spilled get_config() result.
    var back = try program.trace(testing.allocator, .{ .param = .{ .function = 3, .index = 0 } });
    defer back.deinit(testing.allocator);
    try testing.expectEqual(EdgeKind.arg, back.edge(5, 3).?.kind);
    try testing.expectEqual(EdgeKind.ret, back.edge(0, 5).?.kind);
    try testing.expectEqual(EdgeKind.ret, back.edge(3, 5).?.kind);
}

test "a register still holding traced data is not an argument of a call that never set it up" {
    var program = try sampleProgram();
    defer program.deinit(testing.allocator);
    var trace = try program.trace(testing.allocator, .{ .memory = .{ .address = 0x4000 } });
    defer trace.deinit(testing.allocator);
    // reset() still has &config in rcx when it calls abort() with no arguments.
    try testing.expectEqual(access_write, trace.flow.access[8]);
    try testing.expectEqual(@as(?EdgeInfo, null), trace.edge(8, program.externalNode("abort").?));
    // A writer explains where the data comes from; it is not on the side
    // the data flows to.
    const seed = trace.flow.seed_node.?;
    try testing.expect(trace.flow.edgeIn(&trace.graph, 2, seed) != null);
    try testing.expect(trace.flow.edge(&trace.graph, 2, seed) == null);
}

test "result and constant seeds" {
    var program = try sampleProgram();
    defer program.deinit(testing.allocator);
    var result = try program.trace(testing.allocator, .{ .result = 3 });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(EdgeKind.ret, result.edge(3, 5).?.kind);
    try testing.expectEqual(EdgeKind.arg, result.edge(5, 2).?.kind);
    try testing.expectEqual(access_write, result.flow.access[2]); // store() persists the value in config
    var constant = try program.trace(testing.allocator, .{ .constant = 0x1337 });
    defer constant.deinit(testing.allocator);
    const seed = constant.flow.seed_node.?;
    try testing.expectEqual(EdgeKind.use, constant.edge(seed, 7).?.kind);
    try testing.expectEqual(access_read, constant.flow.access[7]);
    try testing.expectEqual(@as(usize, 1), constant.graph.callees(seed).len);
}

test "a local seed starts at its assignment and follows the value both ways" {
    var program = try sampleProgram();
    defer program.deinit(testing.allocator);
    // caller's `local = get_config();` line: the call and the spill to [rbp-0x4].
    var spill = try program.trace(testing.allocator, .{ .local = .{ .function = 5, .lo = 0x1058, .hi = 0x105d } });
    defer spill.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 5), spill.flow.center);
    try testing.expectEqual(EdgeKind.ret, spill.flow.edgeIn(&spill.graph, 0, 5).?.kind); // comes from get_config
    try testing.expectEqual(EdgeKind.arg, spill.flow.edge(&spill.graph, 5, 3).?.kind); // reloaded into twice()
    try testing.expectEqual(EdgeKind.arg, spill.flow.edge(&spill.graph, 5, 2).?.kind); // twice's result into store()
    // A register local: `edi = twice(...)` reaches store() and comes from twice().
    var reg = try program.trace(testing.allocator, .{ .local = .{ .function = 5, .lo = 0x106d, .hi = 0x106d } });
    defer reg.deinit(testing.allocator);
    try testing.expectEqual(EdgeKind.arg, reg.flow.edge(&reg.graph, 5, 2).?.kind);
    try testing.expectEqual(EdgeKind.ret, reg.flow.edgeIn(&reg.graph, 3, 5).?.kind);
    try testing.expectError(error.SeedNotFound, program.trace(testing.allocator, .{ .local = .{ .function = 5, .lo = 0x1080, .hi = 0x1080 } }));
}
