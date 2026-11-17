//! reverse/model — headless symbol, disassembly and jump-history model.
//!
//! The prototype deliberately owns only presentation data: binutils output is
//! parsed here, while process spawning lives in `analysis.zig`. Every parser
//! takes bytes and returns owned values, so tests and the worker share the
//! same path without a filesystem or a window.
const std = @import("std");

pub const max_symbols: usize = 200_000;
pub const default_unknown_size: u64 = 0x400;

/// Byte span disassembled for one symbol. Zero and absurd sizes fall back to
/// `default_unknown_size` so a bad nm row cannot request the whole address
/// space; the UI uses the same value to mark the function's extent.
pub fn instructionExtent(size: u64) u64 {
    return if (size == 0 or size > 1024 * 1024) default_unknown_size else size;
}

pub const Symbol = struct {
    /// Name as emitted by nm/objdump (already demangled by `-C`).
    raw_name: []u8,
    /// Display name; starts equal to raw_name and changes with a rename.
    display_name: []u8,
    address: u64,
    /// Byte extent. Zero is normalised from the next function start.
    size: u64 = 0,

    pub fn deinit(self: *Symbol, allocator: std.mem.Allocator) void {
        allocator.free(self.raw_name);
        allocator.free(self.display_name);
    }
};

pub const Library = struct {
    /// Short group title: `libc`, `libSDL3`, ...
    name: []u8,
    path: []u8,
    symbols: []Symbol,
    expanded: bool = false,

    pub fn deinit(self: *Library, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.path);
        for (self.symbols) |*symbol| symbol.deinit(allocator);
        allocator.free(self.symbols);
    }
};

pub const AsmLine = struct {
    address: u64,
    text: []u8,
};

/// Identifier kinds r2ghidra annotates. `other` covers address-only spans,
/// syntax highlighting and anything a newer plugin adds.
pub const DecompKind = enum { function, global, local, parameter, constant, other };

pub const DecompAnnotation = struct {
    /// Byte offsets into `Decompilation.code`.
    start: usize,
    end: usize,
    /// Instruction/global address this span maps to, when the plugin knows it.
    address: ?u64 = null,
    kind: DecompKind = .other,
    /// Identifier text as emitted by the decompiler (empty for address spans).
    name: []u8 = &.{},

    pub fn deinit(self: *DecompAnnotation, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

pub const max_decompile_bytes: usize = 16 * 1024 * 1024;
pub const max_decompile_annotations: usize = 400_000;

/// One decompiled function plus the source-to-address annotations that make
/// hover linking possible. Lines are derived from `line_starts`; annotations
/// keep original code offsets even when the view substitutes renamed names.
pub const Decompilation = struct {
    code: []u8 = &.{},
    annotations: []DecompAnnotation = &.{},
    line_starts: []usize = &.{},

    pub fn deinit(self: *Decompilation, allocator: std.mem.Allocator) void {
        allocator.free(self.code);
        for (self.annotations) |*annotation| annotation.deinit(allocator);
        allocator.free(self.annotations);
        allocator.free(self.line_starts);
    }

    pub fn lineCount(self: *const Decompilation) usize {
        return self.line_starts.len;
    }

    pub fn lineRange(self: *const Decompilation, index: usize) ?struct { start: usize, end: usize } {
        if (index >= self.line_starts.len) return null;
        const start = self.line_starts[index];
        const end = if (index + 1 < self.line_starts.len)
            self.line_starts[index + 1] - 1
        else
            self.code.len;
        return .{ .start = start, .end = end };
    }

    pub fn lineAt(self: *const Decompilation, offset: usize) usize {
        var lo: usize = 0;
        var hi: usize = self.line_starts.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.line_starts[mid] <= offset) lo = mid else hi = mid;
        }
        return lo;
    }

    /// Instruction addresses attached to one decompiled line.
    pub fn appendLineAddresses(
        self: *const Decompilation,
        allocator: std.mem.Allocator,
        line: usize,
        out: *std.ArrayList(u64),
    ) !void {
        const range = self.lineRange(line) orelse return;
        for (self.annotations) |annotation| {
            const address = annotation.address orelse continue;
            if (annotation.end <= range.start or annotation.start >= range.end) continue;
            if (std.mem.indexOfScalar(u64, out.items, address) != null) continue;
            try out.append(allocator, address);
        }
    }

    /// First decompiled line that mentions `address`, for assembly clicks.
    pub fn lineForAddress(self: *const Decompilation, address: u64) ?usize {
        for (self.annotations) |annotation| {
            if (annotation.address == address) return self.lineAt(annotation.start);
        }
        return null;
    }

    /// Address the line's statement starts at: an `offset` annotation when
    /// present, else any address on the line.
    pub fn lineAddress(self: *const Decompilation, line: usize) ?u64 {
        const range = self.lineRange(line) orelse return null;
        var fallback: ?u64 = null;
        for (self.annotations) |annotation| {
            const address = annotation.address orelse continue;
            if (annotation.end <= range.start or annotation.start >= range.end) continue;
            if (annotation.kind == .other) return address;
            if (fallback == null) fallback = address;
        }
        return fallback;
    }
};

/// Parse `pdgj` output. The plugin reports failures as `{"errors":[...]}`,
/// which becomes `error.DecompilerUnavailable`; callers keep their own text.
pub fn parseDecompilation(allocator: std.mem.Allocator, bytes: []const u8) !Decompilation {
    if (bytes.len > max_decompile_bytes) return error.DecompilationTooLarge;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidDecompilation,
    };
    if (root.get("errors") != null) return error.NoFunction;
    const code_value = root.get("code") orelse return error.InvalidDecompilation;
    const code_text = switch (code_value) {
        .string => |text| text,
        else => return error.InvalidDecompilation,
    };
    // r2ghidra prefixes the function with a newline, which would otherwise
    // leave an empty first row between the pane title and the signature.
    var trim: usize = 0;
    while (trim < code_text.len and (code_text[trim] == '\n' or code_text[trim] == '\r')) : (trim += 1) {}
    const code = try allocator.dupe(u8, code_text[trim..]);
    errdefer allocator.free(code);

    var annotations: std.ArrayList(DecompAnnotation) = .empty;
    errdefer {
        for (annotations.items) |*annotation| annotation.deinit(allocator);
        annotations.deinit(allocator);
    }
    if (root.get("annotations")) |value| switch (value) {
        .array => |array| for (array.items) |item| {
            if (annotations.items.len >= max_decompile_annotations) break;
            const object = switch (item) {
                .object => |object| object,
                else => continue,
            };
            const raw_start = jsonUsize(object.get("start")) orelse continue;
            const raw_end = jsonUsize(object.get("end")) orelse continue;
            if (raw_start >= raw_end or raw_end > code_text.len) continue;
            const start = raw_start -| trim;
            const end = raw_end -| trim;
            if (start >= end or end > code.len) continue;
            const kind_text = jsonString(object.get("type")) orelse "";
            const kind: DecompKind = if (std.mem.eql(u8, kind_text, "function_name"))
                .function
            else if (std.mem.eql(u8, kind_text, "global_variable"))
                .global
            else if (std.mem.eql(u8, kind_text, "local_variable"))
                .local
            else if (std.mem.eql(u8, kind_text, "function_parameter"))
                .parameter
            else if (std.mem.eql(u8, kind_text, "constant_variable"))
                .constant
            else
                .other;
            const name_text = jsonString(object.get("name")) orelse "";
            const address = jsonU64(object.get("offset"));
            if (name_text.len == 0 and address == null) continue;
            try annotations.append(allocator, .{
                .start = start,
                .end = end,
                .address = address,
                .kind = kind,
                .name = try allocator.dupe(u8, name_text),
            });
        },
        else => {},
    };
    std.mem.sort(DecompAnnotation, annotations.items, {}, struct {
        fn lessThan(_: void, a: DecompAnnotation, b: DecompAnnotation) bool {
            if (a.start != b.start) return a.start < b.start;
            return a.end > b.end;
        }
    }.lessThan);

    var starts: std.ArrayList(usize) = .empty;
    errdefer starts.deinit(allocator);
    try starts.append(allocator, 0);
    for (code, 0..) |byte, index| {
        if (byte == '\n') try starts.append(allocator, index + 1);
    }
    return .{
        .code = code,
        .annotations = try annotations.toOwnedSlice(allocator),
        .line_starts = try starts.toOwnedSlice(allocator),
    };
}

fn jsonString(value: ?std.json.Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |text| text,
        else => null,
    };
}

fn jsonUsize(value: ?std.json.Value) ?usize {
    const integer = jsonU64(value) orelse return null;
    return std.math.cast(usize, integer);
}

fn jsonU64(value: ?std.json.Value) ?u64 {
    return switch (value orelse return null) {
        .integer => |integer| if (integer >= 0) @intCast(integer) else null,
        else => null,
    };
}

fn jsonAddress(value: ?std.json.Value) ?u64 {
    return switch (value orelse return null) {
        .integer => |integer| if (integer >= 0) @intCast(integer) else null,
        .string => |text| parseHexAddress(text),
        else => null,
    };
}

pub const max_xrefs: usize = 10_000;

/// One radare2 `axtj` row: an instruction or data location that refers to the
/// queried address. `function_address`/`function_name` identify the containing
/// function radare2 reported, so navigation does not depend on our own nm
/// extents.
pub const Xref = struct {
    from: u64,
    kind: []u8,
    opcode: []u8,
    function_address: ?u64 = null,
    function_name: []u8 = &.{},
    reference: []u8 = &.{},

    pub fn deinit(self: *Xref, allocator: std.mem.Allocator) void {
        allocator.free(self.kind);
        allocator.free(self.opcode);
        allocator.free(self.function_name);
        allocator.free(self.reference);
    }
};

/// Parse `axtj` output. Radare2 prints `from` as a JSON integer; string
/// addresses are accepted too because the command also emits them as
/// quoted hex in some versions. Malformed rows are skipped, never fatal.
pub fn parseXrefs(allocator: std.mem.Allocator, bytes: []const u8) ![]Xref {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const array = switch (parsed.value) {
        .array => |value| value,
        else => return error.InvalidXrefs,
    };
    var out: std.ArrayList(Xref) = .empty;
    errdefer {
        for (out.items) |*xref| xref.deinit(allocator);
        out.deinit(allocator);
    }
    for (array.items) |item| {
        if (out.items.len >= max_xrefs) break;
        const xref = parseXrefRow(allocator, item) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        out.append(allocator, xref) catch |err| {
            var owned = xref;
            owned.deinit(allocator);
            return err;
        };
    }
    std.mem.sort(Xref, out.items, {}, struct {
        fn lessThan(_: void, a: Xref, b: Xref) bool {
            if (a.from != b.from) return a.from < b.from;
            return std.mem.lessThan(u8, a.kind, b.kind);
        }
    }.lessThan);
    var write: usize = 0;
    for (out.items) |xref| {
        if (write != 0) {
            const previous = out.items[write - 1];
            if (previous.from == xref.from and std.mem.eql(u8, previous.kind, xref.kind)) {
                var duplicate = xref;
                duplicate.deinit(allocator);
                continue;
            }
        }
        out.items[write] = xref;
        write += 1;
    }
    out.shrinkRetainingCapacity(write);
    return out.toOwnedSlice(allocator);
}

fn parseXrefRow(allocator: std.mem.Allocator, item: std.json.Value) !Xref {
    const object = switch (item) {
        .object => |value| value,
        else => return error.InvalidXrefRow,
    };
    const from = jsonAddress(object.get("from")) orelse return error.InvalidXrefRow;
    const kind = try allocator.dupe(u8, jsonString(object.get("type")) orelse "");
    errdefer allocator.free(kind);
    const opcode = try allocator.dupe(u8, jsonString(object.get("opcode")) orelse "");
    errdefer allocator.free(opcode);
    const function_name = try allocator.dupe(u8, jsonString(object.get("fcn_name")) orelse "");
    errdefer allocator.free(function_name);
    const reference = try allocator.dupe(u8, jsonString(object.get("refname")) orelse "");
    errdefer allocator.free(reference);
    return .{
        .from = from,
        .kind = kind,
        .opcode = opcode,
        .function_address = jsonAddress(object.get("fcn_addr")),
        .function_name = function_name,
        .reference = reference,
    };
}

/// One printable run found by `strings`. `address` is the virtual address the
/// disassembler uses, mapped from the file offset through the ELF sections.
pub const StringEntry = struct {
    address: u64,
    text: []u8,

    pub fn deinit(self: *StringEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

pub const Target = struct {
    raw_name: []const u8,
    display_name: []const u8,
    address: u64,
    size: u64,
    /// Null for a symbol in the analysed executable/object.
    library_index: ?usize,
};

/// One function's address namespace: equal virtual addresses in the analysed
/// file and a shared library are different functions.
pub const CodeLocation = struct {
    address: u64,
    library: ?usize,

    pub fn eql(a: CodeLocation, b: CodeLocation) bool {
        return a.address == b.address and a.library == b.library;
    }
};

/// Revisits are a session cache, not an archive: navigation only needs the
/// last few functions. The count bound caps the worst case at
/// `max_cached_panes * max_decompile_bytes` (8 x 16 MiB); typical entries are
/// a few KiB.
pub const max_cached_panes: usize = 8;

const CachedAssembly = struct { location: CodeLocation, lines: []AsmLine };
const CachedDecompilation = struct { location: CodeLocation, value: Decompilation };

/// Palette slots for `h` word marks; the UI owns the actual colors.
pub const highlight_colors: u8 = 6;

pub const Project = struct {
    allocator: std.mem.Allocator,
    binary_path: []u8,
    display_name: []u8,
    app_symbols: []Symbol = &.{},
    libraries: []Library = &.{},
    strings: []StringEntry = &.{},
    /// First `PT_LOAD` virtual address from the ELF program headers. Zero for
    /// PIE/shared objects, where the tool-reported addresses are already
    /// relative to the image base.
    image_base: u64 = 0,
    assembly: []AsmLine = &.{},
    assembly_label: []u8 = &.{},
    assembly_address: u64 = 0,
    decompilation: ?Decompilation = null,
    decompilation_address: u64 = 0,
    /// Panes parked on navigation away. A revisit moves them back into the
    /// active fields, so no second r2/Ghidra run is needed.
    assembly_cache: std.ArrayList(CachedAssembly) = .empty,
    decompilation_cache: std.ArrayList(CachedDecompilation) = .empty,
    /// Every function/global name, keyed by portable image name + address,
    /// so equal raw names in different images or translation units never
    /// rename each other.
    address_renames: std.StringHashMap([]u8),
    /// Metadata v1/v2 named functions by raw name in every image. Resolved
    /// into `address_renames` when analysis lands; unmatched ones are kept
    /// and saved again so a changed binary does not lose them.
    legacy_renames: std.StringHashMap([]u8),
    /// Local/parameter renames keyed by image + function address + original name.
    variable_renames: std.StringHashMap([]u8),
    /// Decompiler type spellings keyed by the name originally emitted by
    /// r2ghidra. Applied to raw code segments only, never to identifiers.
    type_renames: std.StringHashMap([]u8),
    /// `h` word marks keyed like `variable_renames` (image + function address
    /// + displayed word); the value is a palette slot below `highlight_colors`.
    highlights: std.StringHashMapUnmanaged(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, binary_path: []const u8) !Project {
        const path = try allocator.dupe(u8, binary_path);
        errdefer allocator.free(path);
        const name = try allocator.dupe(u8, std.fs.path.basename(binary_path));
        return .{
            .allocator = allocator,
            .binary_path = path,
            .display_name = name,
            .address_renames = std.StringHashMap([]u8).init(allocator),
            .legacy_renames = std.StringHashMap([]u8).init(allocator),
            .variable_renames = std.StringHashMap([]u8).init(allocator),
            .type_renames = std.StringHashMap([]u8).init(allocator),
        };
    }

    pub fn deinit(self: *Project) void {
        const allocator = self.allocator;
        allocator.free(self.binary_path);
        allocator.free(self.display_name);
        for (self.app_symbols) |*symbol| symbol.deinit(allocator);
        allocator.free(self.app_symbols);
        for (self.libraries) |*library| library.deinit(allocator);
        allocator.free(self.libraries);
        for (self.strings) |*entry| entry.deinit(allocator);
        allocator.free(self.strings);
        self.clearAssembly();
        self.clearDecompilation();
        for (self.assembly_cache.items) |entry| self.freeAssemblyLines(entry.lines);
        self.assembly_cache.deinit(allocator);
        for (self.decompilation_cache.items) |*entry| entry.value.deinit(allocator);
        self.decompilation_cache.deinit(allocator);
        freeOverlays(allocator, &self.address_renames);
        freeOverlays(allocator, &self.legacy_renames);
        freeOverlays(allocator, &self.variable_renames);
        freeOverlays(allocator, &self.type_renames);
        var marks = self.highlights.keyIterator();
        while (marks.next()) |key| allocator.free(key.*);
        self.highlights.deinit(allocator);
    }

    fn freeOverlays(allocator: std.mem.Allocator, map: *std.StringHashMap([]u8)) void {
        var it = map.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        map.deinit();
    }

    /// Replaces app symbols and libraries with worker-parsed values. The
    /// project takes ownership; a failed call leaves the old model intact.
    pub fn adopt(self: *Project, app_symbols: []Symbol, libraries: []Library) void {
        const allocator = self.allocator;
        for (self.app_symbols) |*symbol| symbol.deinit(allocator);
        allocator.free(self.app_symbols);
        for (self.libraries) |*library| library.deinit(allocator);
        allocator.free(self.libraries);
        self.app_symbols = app_symbols;
        self.libraries = libraries;
        self.applyRenames();
    }

    pub fn adoptStrings(self: *Project, strings: []StringEntry) void {
        for (self.strings) |*entry| entry.deinit(self.allocator);
        self.allocator.free(self.strings);
        self.strings = strings;
    }

    pub fn setAssembly(self: *Project, label: []const u8, address: u64, lines: []AsmLine) !void {
        const replacement = try self.allocator.dupe(u8, label);
        self.clearAssembly();
        self.assembly = lines;
        self.assembly_address = address;
        self.assembly_label = replacement;
    }

    pub fn relabelAssembly(self: *Project, label: []const u8) !void {
        const replacement = try self.allocator.dupe(u8, label);
        self.allocator.free(self.assembly_label);
        self.assembly_label = replacement;
    }

    /// Restores a metadata v1/v2 raw-name rename; `applyRenames` resolves it
    /// to image+address names once analysis lands.
    pub fn putLegacyRename(self: *Project, raw: []const u8, new_name: []const u8) !void {
        try self.putOverlay(&self.legacy_renames, raw, new_name);
    }

    pub fn clearAssembly(self: *Project) void {
        self.freeAssemblyLines(self.assembly);
        self.allocator.free(self.assembly_label);
        self.assembly = &.{};
        self.assembly_label = &.{};
        self.assembly_address = 0;
    }

    fn freeAssemblyLines(self: *Project, lines: []AsmLine) void {
        for (lines) |line| self.allocator.free(line.text);
        self.allocator.free(lines);
    }

    pub fn clearDecompilation(self: *Project) void {
        if (self.decompilation) |*decompilation| decompilation.deinit(self.allocator);
        self.decompilation = null;
        self.decompilation_address = 0;
    }

    pub fn setDecompilation(self: *Project, address: u64, decompilation: Decompilation) void {
        self.clearDecompilation();
        self.decompilation = decompilation;
        self.decompilation_address = address;
    }

    fn freeCachedDecompilation(self: *Project, entry: CachedDecompilation) void {
        var value = entry.value;
        value.deinit(self.allocator);
    }

    fn takeCachedAssembly(self: *Project, location: CodeLocation) ?CachedAssembly {
        for (self.assembly_cache.items, 0..) |entry, index| {
            if (!entry.location.eql(location)) continue;
            return self.assembly_cache.orderedRemove(index);
        }
        return null;
    }

    fn takeCachedDecompilation(self: *Project, location: CodeLocation) ?CachedDecompilation {
        for (self.decompilation_cache.items, 0..) |entry, index| {
            if (!entry.location.eql(location)) continue;
            return self.decompilation_cache.orderedRemove(index);
        }
        return null;
    }

    /// Parks both panes of the function being left. A later `C-o`/`C-u`
    /// revisit takes them back instead of spawning radare2 again.
    pub fn stashPanes(self: *Project, location: CodeLocation) void {
        self.stashAssembly(location);
        self.stashDecompilation(location);
    }

    pub fn stashAssembly(self: *Project, location: CodeLocation) void {
        if (self.assembly.len == 0 or self.assembly_address != location.address) return;
        const lines = self.assembly;
        self.assembly = &.{};
        self.assembly_address = 0;
        self.allocator.free(self.assembly_label);
        self.assembly_label = &.{};
        if (self.takeCachedAssembly(location)) |old| self.freeAssemblyLines(old.lines);
        if (self.assembly_cache.items.len >= max_cached_panes) {
            const oldest = self.assembly_cache.orderedRemove(0);
            self.freeAssemblyLines(oldest.lines);
        }
        self.assembly_cache.append(self.allocator, .{
            .location = location,
            .lines = lines,
        }) catch self.freeAssemblyLines(lines);
    }

    pub fn stashDecompilation(self: *Project, location: CodeLocation) void {
        const value = self.decompilation orelse return;
        if (self.decompilation_address != location.address) return;
        self.decompilation = null;
        self.decompilation_address = 0;
        if (self.takeCachedDecompilation(location)) |old| self.freeCachedDecompilation(old);
        if (self.decompilation_cache.items.len >= max_cached_panes) {
            self.freeCachedDecompilation(self.decompilation_cache.orderedRemove(0));
        }
        self.decompilation_cache.append(self.allocator, .{
            .location = location,
            .value = value,
        }) catch self.freeCachedDecompilation(.{ .location = location, .value = value });
    }

    /// Installs a parked disassembly under the current display name. False
    /// means this session never loaded the function.
    pub fn restoreAssembly(self: *Project, location: CodeLocation, label: []const u8) !bool {
        const entry = self.takeCachedAssembly(location) orelse return false;
        self.clearAssembly();
        self.assembly = entry.lines;
        self.assembly_address = entry.location.address;
        errdefer self.clearAssembly();
        self.assembly_label = try self.allocator.dupe(u8, label);
        return true;
    }

    /// Installs a parked decompilation. Raw decompiler output is cached;
    /// persisted renames are applied at render time, so names stay current.
    pub fn restoreDecompilation(self: *Project, location: CodeLocation) bool {
        const entry = self.takeCachedDecompilation(location) orelse return false;
        self.setDecompilation(entry.location.address, entry.value);
        return true;
    }

    pub fn libraryIdentity(self: *const Project, library: ?usize) ?[]const u8 {
        const index = library orelse return null;
        return std.fs.path.basename(self.libraries[index].path);
    }

    fn overlayKey(buf: []u8, address: u64, library: ?[]const u8, name: ?[]const u8) ?[]const u8 {
        return if (name) |variable|
            std.fmt.bufPrint(buf, "{s}\x00{x}\x00{s}", .{ library orelse "", address, variable }) catch null
        else
            std.fmt.bufPrint(buf, "{s}\x00{x}", .{ library orelse "", address }) catch null;
    }

    pub const OverlayKey = struct { library: ?[]const u8, address: u64, name: []const u8 };

    /// Inverse of `overlayKey`, for serialisation. `name` is empty for
    /// address renames.
    pub fn parseOverlayKey(key: []const u8) ?OverlayKey {
        const first = std.mem.indexOfScalar(u8, key, 0) orelse return null;
        const rest = key[first + 1 ..];
        const second = std.mem.indexOfScalar(u8, rest, 0);
        return .{
            .library = if (first == 0) null else key[0..first],
            .address = std.fmt.parseInt(u64, if (second) |end| rest[0..end] else rest, 16) catch return null,
            .name = if (second) |end| rest[end + 1 ..] else "",
        };
    }

    /// Names a function or global. Loaded symbols at that address in that
    /// image (aliases included) show the new name immediately.
    pub fn putAddressRename(self: *Project, address: u64, new_name: []const u8, library: ?usize) !void {
        try self.restoreAddressRename(address, new_name, self.libraryIdentity(library));
        const symbols = if (library) |index| self.libraries[index].symbols else self.app_symbols;
        for (symbols) |*symbol| {
            if (symbol.address == address) self.refreshDisplay(symbol, library);
        }
    }

    pub fn restoreAddressRename(self: *Project, address: u64, new_name: []const u8, library: ?[]const u8) !void {
        var buffer: [std.Io.Dir.max_path_bytes + 600]u8 = undefined;
        const key = overlayKey(&buffer, address, library, null) orelse return error.NameTooLong;
        try self.putOverlay(&self.address_renames, key, new_name);
    }

    fn addressName(self: *const Project, address: u64, library: ?usize) ?[]const u8 {
        var buffer: [std.Io.Dir.max_path_bytes + 600]u8 = undefined;
        const key = overlayKey(&buffer, address, self.libraryIdentity(library), null) orelse return null;
        return self.address_renames.get(key);
    }

    pub fn putVariableRename(self: *Project, address: u64, name: []const u8, new_name: []const u8, library: ?usize) !void {
        try self.restoreVariableRename(address, name, new_name, self.libraryIdentity(library));
    }

    pub fn restoreVariableRename(self: *Project, address: u64, name: []const u8, new_name: []const u8, library: ?[]const u8) !void {
        if (name.len == 0 or name.len > 512) return error.InvalidRename;
        var buffer: [std.Io.Dir.max_path_bytes + 600]u8 = undefined;
        const key = overlayKey(&buffer, address, library, name) orelse return error.NameTooLong;
        try self.putOverlay(&self.variable_renames, key, new_name);
    }

    fn putOverlay(self: *Project, map: *std.StringHashMap([]u8), name: []const u8, new_name: []const u8) !void {
        if (new_name.len == 0 or new_name.len > 512) return error.InvalidRename;
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        const value = try self.allocator.dupe(u8, new_name);
        errdefer self.allocator.free(value);
        const entry = try map.getOrPut(key);
        if (entry.found_existing) {
            self.allocator.free(key);
            self.allocator.free(entry.value_ptr.*);
        }
        entry.value_ptr.* = value;
    }

    pub fn variableName(self: *const Project, address: u64, name: []const u8, library: ?usize) ?[]const u8 {
        var buffer: [std.Io.Dir.max_path_bytes + 600]u8 = undefined;
        const key = overlayKey(&buffer, address, self.libraryIdentity(library), name) orelse return null;
        return self.variable_renames.get(key);
    }

    pub fn highlightColor(self: *const Project, address: u64, word: []const u8, library: ?usize) ?u8 {
        var buffer: [std.Io.Dir.max_path_bytes + 600]u8 = undefined;
        const key = overlayKey(&buffer, address, self.libraryIdentity(library), word) orelse return null;
        return self.highlights.get(key);
    }

    /// Marks `word` inside one function with the first palette slot that
    /// function does not use yet, or removes its mark. Null means removed.
    pub fn toggleHighlight(self: *Project, address: u64, word: []const u8, library: ?usize) !?u8 {
        const identity = self.libraryIdentity(library);
        var buffer: [std.Io.Dir.max_path_bytes + 600]u8 = undefined;
        const key = overlayKey(&buffer, address, identity, word) orelse return error.NameTooLong;
        if (self.highlights.fetchRemove(key)) |entry| {
            self.allocator.free(entry.key);
            return null;
        }
        var used: [highlight_colors]bool = @splat(false);
        var count: usize = 0;
        var it = self.highlights.iterator();
        while (it.next()) |entry| {
            const parsed = parseOverlayKey(entry.key_ptr.*) orelse continue;
            if (parsed.address != address or !std.mem.eql(u8, parsed.library orelse "", identity orelse "")) continue;
            used[entry.value_ptr.*] = true;
            count += 1;
        }
        const color: u8 = for (used, 0..) |taken, slot| {
            if (!taken) break @intCast(slot);
        } else @intCast(count % highlight_colors);
        try self.restoreHighlight(address, word, color, identity);
        return color;
    }

    pub const Mark = struct { word: []u8, color: u8 };

    /// Drops the marks of one function whose word appears as a whole word in
    /// `text` (what one pane shows) and appends each to `removed` (words
    /// owned by `allocator`), so the change can be undone.
    pub fn clearHighlights(self: *Project, address: u64, library: ?usize, text: []const u8, allocator: std.mem.Allocator, removed: *std.ArrayList(Mark)) !void {
        const identity = self.libraryIdentity(library);
        outer: while (true) {
            var it = self.highlights.iterator();
            while (it.next()) |entry| {
                const parsed = parseOverlayKey(entry.key_ptr.*) orelse continue;
                if (parsed.address != address or !std.mem.eql(u8, parsed.library orelse "", identity orelse "")) continue;
                if (!containsWord(text, parsed.name)) continue;
                const word = try allocator.dupe(u8, parsed.name);
                removed.append(allocator, .{ .word = word, .color = entry.value_ptr.* }) catch |err| {
                    allocator.free(word);
                    return err;
                };
                const owned = entry.key_ptr.*;
                self.highlights.removeByPtr(entry.key_ptr);
                self.allocator.free(owned);
                continue :outer; // removal invalidates the iterator
            }
            return;
        }
    }

    pub fn removeHighlight(self: *Project, address: u64, word: []const u8, library: ?usize) void {
        var buffer: [std.Io.Dir.max_path_bytes + 600]u8 = undefined;
        const key = overlayKey(&buffer, address, self.libraryIdentity(library), word) orelse return;
        if (self.highlights.fetchRemove(key)) |entry| self.allocator.free(entry.key);
    }

    fn containsWord(text: []const u8, word: []const u8) bool {
        if (word.len == 0) return false;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, word)) |start| {
            const end = start + word.len;
            from = start + 1;
            const before_ok = start == 0 or !(text[start - 1] == '_' or std.ascii.isAlphanumeric(text[start - 1]));
            const after_ok = end == text.len or !(text[end] == '_' or std.ascii.isAlphanumeric(text[end]));
            if (before_ok and after_ok) return true;
        }
        return false;
    }

    pub fn restoreHighlight(self: *Project, address: u64, word: []const u8, color: u8, library: ?[]const u8) !void {
        if (word.len == 0 or word.len > 512 or color >= highlight_colors) return error.InvalidHighlight;
        var buffer: [std.Io.Dir.max_path_bytes + 600]u8 = undefined;
        const key = overlayKey(&buffer, address, library, word) orelse return error.NameTooLong;
        const entry = try self.highlights.getOrPut(self.allocator, key);
        if (!entry.found_existing) {
            entry.key_ptr.* = self.allocator.dupe(u8, key) catch |err| {
                self.highlights.removeByPtr(entry.key_ptr);
                return err;
            };
        }
        entry.value_ptr.* = color;
    }

    /// Stores a type spelling. `name` may be the emitted type (`undefined4`)
    /// or the replacement currently displayed (`int`), so changing a type a
    /// second time updates the existing overlay instead of chaining it.
    pub fn putTypeRename(self: *Project, name: []const u8, new_name: []const u8) !void {
        const trimmed = std.mem.trim(u8, name, " \t\r\n");
        if (trimmed.len == 0 or trimmed.len > 512 or new_name.len == 0 or new_name.len > 512)
            return error.InvalidTypeName;
        if (self.type_renames.contains(trimmed)) {
            try self.restoreTypeRename(trimmed, new_name);
            return;
        }
        var found: ?*[]u8 = null;
        var value_it = self.type_renames.valueIterator();
        while (value_it.next()) |value| {
            if (std.mem.eql(u8, value.*, trimmed)) {
                found = value;
                break;
            }
        }
        if (found) |value| {
            const replacement = try self.allocator.dupe(u8, new_name);
            self.allocator.free(value.*);
            value.* = replacement;
            return;
        }
        try self.restoreTypeRename(trimmed, new_name);
    }

    /// Durable keys are originals, not displayed replacements.
    pub fn restoreTypeRename(self: *Project, name: []const u8, new_name: []const u8) !void {
        if (name.len == 0 or name.len > 512) return error.InvalidTypeName;
        try self.putOverlay(&self.type_renames, name, new_name);
    }

    pub fn typeName(self: *const Project, name: []const u8) ?[]const u8 {
        return self.type_renames.get(name);
    }

    /// Appends decompiler C text with type spellings substituted. Strings and
    /// comments are copied verbatim so prose and literals are never rewritten.
    pub fn appendRenamedCode(
        self: *const Project,
        allocator: std.mem.Allocator,
        out: *std.ArrayList(u8),
        code: []const u8,
    ) !void {
        if (self.type_renames.count() == 0) {
            try out.appendSlice(allocator, code);
            return;
        }
        var i: usize = 0;
        var run_start: usize = 0;
        while (i < code.len) {
            const ch = code[i];
            if (ch == '/' and i + 1 < code.len and code[i + 1] == '/') {
                i = if (std.mem.indexOfScalarPos(u8, code, i + 2, '\n')) |end| end + 1 else code.len;
                continue;
            }
            if (ch == '/' and i + 1 < code.len and code[i + 1] == '*') {
                i = if (std.mem.indexOfPos(u8, code, i + 2, "*/")) |close| close + 2 else code.len;
                continue;
            }
            if (ch == '"' or ch == '\'') {
                i += 1;
                while (i < code.len) : (i += 1) {
                    if (code[i] == '\\') {
                        i += 1;
                        continue;
                    }
                    if (code[i] == ch) {
                        i += 1;
                        break;
                    }
                }
                continue;
            }
            if (ch == '_' or std.ascii.isAlphabetic(ch)) {
                const start = i;
                i += 1;
                while (i < code.len and (code[i] == '_' or std.ascii.isAlphanumeric(code[i]))) i += 1;
                if (self.type_renames.get(code[start..i])) |replacement| {
                    try out.appendSlice(allocator, code[run_start..start]);
                    try out.appendSlice(allocator, replacement);
                    run_start = i;
                }
                continue;
            }
            i += 1;
        }
        try out.appendSlice(allocator, code[run_start..]);
    }

    pub fn displayForAddress(self: *const Project, address: u64, library: ?usize) ?[]const u8 {
        if (self.addressName(address, library)) |renamed| return renamed;
        if (self.targetByLocation(address, library)) |target| return target.display_name;
        return null;
    }

    /// What the decompiler should show for one annotated identifier.
    pub fn decompTokenName(self: *const Project, function_address: u64, annotation: DecompAnnotation, library: ?usize) []const u8 {
        switch (annotation.kind) {
            .function, .global => {
                if (annotation.address) |address| {
                    if (self.displayForAddress(address, library)) |name| return name;
                }
                return stripSymbolPrefix(annotation.name);
            },
            .local, .parameter => return self.variableName(function_address, annotation.name, library) orelse annotation.name,
            .constant, .other => return annotation.name,
        }
    }

    /// Whole decompiled function with every persisted rename applied; used by
    /// the agent protocol so an outside LLM reads the same names as the window.
    pub fn renderDecompilation(self: *const Project, allocator: std.mem.Allocator, library: ?usize) ![]u8 {
        const decompilation = self.decompilation orelse return allocator.dupe(u8, "");
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var cursor: usize = 0;
        for (decompilation.annotations) |annotation| {
            if (annotation.name.len == 0) continue;
            if (annotation.start < cursor or annotation.end > decompilation.code.len) continue;
            try self.appendRenamedCode(allocator, &out, decompilation.code[cursor..annotation.start]);
            try out.appendSlice(allocator, self.decompTokenName(self.decompilation_address, annotation, library));
            cursor = annotation.end;
        }
        try self.appendRenamedCode(allocator, &out, decompilation.code[cursor..]);
        return out.toOwnedSlice(allocator);
    }

    /// Applies every persisted rename to freshly analysed symbols.
    pub fn applyRenames(self: *Project) void {
        if (self.legacy_renames.count() != 0) self.resolveLegacyRenames();
        for (self.app_symbols) |*symbol| self.refreshDisplay(symbol, null);
        for (self.libraries, 0..) |*library, index| for (library.symbols) |*symbol| self.refreshDisplay(symbol, index);
    }

    /// A legacy raw-name rename applied to every image; give each matching
    /// symbol its own address name (existing address names win), then drop
    /// the resolved raw keys.
    fn resolveLegacyRenames(self: *Project) void {
        for (self.app_symbols) |symbol| self.resolveLegacy(symbol, null);
        for (self.libraries, 0..) |library, index| for (library.symbols) |symbol| self.resolveLegacy(symbol, index);
        for (self.app_symbols) |symbol| self.dropLegacy(symbol.raw_name);
        for (self.libraries) |library| for (library.symbols) |symbol| self.dropLegacy(symbol.raw_name);
    }

    fn resolveLegacy(self: *Project, symbol: Symbol, library: ?usize) void {
        const name = self.legacy_renames.get(symbol.raw_name) orelse return;
        if (self.addressName(symbol.address, library) != null) return;
        self.restoreAddressRename(symbol.address, name, self.libraryIdentity(library)) catch {};
    }

    fn dropLegacy(self: *Project, raw: []const u8) void {
        const entry = self.legacy_renames.fetchRemove(raw) orelse return;
        self.allocator.free(entry.key);
        self.allocator.free(entry.value);
    }

    fn refreshDisplay(self: *Project, symbol: *Symbol, library: ?usize) void {
        const desired = self.addressName(symbol.address, library) orelse symbol.raw_name;
        if (std.mem.eql(u8, symbol.display_name, desired)) return;
        const replacement = self.allocator.dupe(u8, desired) catch return;
        self.allocator.free(symbol.display_name);
        symbol.display_name = replacement;
    }

    /// Renames by current display name, raw name, or address. The first match
    /// in the analysed binary wins; library symbols are the fallback. Only
    /// that image's symbols at the matched address change.
    pub fn rename(self: *Project, query: []const u8, new_name: []const u8) !bool {
        if (new_name.len == 0 or new_name.len > 512) return false;
        const found = self.findSymbol(query) orelse return false;
        try self.putAddressRename(found.address, new_name, found.library_index);
        return true;
    }

    pub fn findSymbol(self: *const Project, query: []const u8) ?Target {
        const trimmed = std.mem.trim(u8, query, " \t\r\n");
        if (trimmed.len == 0) return null;
        const address_query = parseHexAddress(trimmed);
        if (findIn(self.app_symbols, null, trimmed, address_query, true, false)) |hit| return hit;
        for (self.libraries, 0..) |library, index| {
            if (findIn(library.symbols, index, trimmed, address_query, true, false)) |hit| return hit;
        }
        if (findIn(self.app_symbols, null, trimmed, address_query, false, false)) |hit| return hit;
        for (self.libraries, 0..) |library, index| {
            if (findIn(library.symbols, index, trimmed, address_query, false, false)) |hit| return hit;
        }
        if (findIn(self.app_symbols, null, trimmed, address_query, false, true)) |hit| return hit;
        for (self.libraries, 0..) |library, index| {
            if (findIn(library.symbols, index, trimmed, address_query, false, true)) |hit| return hit;
        }
        return null;
    }

    pub fn targetByLocation(self: *const Project, address: u64, library_index: ?usize) ?Target {
        if (library_index) |index| {
            if (index >= self.libraries.len) return null;
            for (self.libraries[index].symbols) |*symbol| {
                if (symbol.address == address) return targetOf(symbol, index);
            }
            return null;
        }
        for (self.app_symbols) |*symbol| {
            if (symbol.address == address) return targetOf(symbol, null);
        }
        return null;
    }

    /// Calls in decompiled code can cross libraries; the annotation only gives
    /// an address, so search every namespace before falling back to an address
    /// rename.
    pub fn targetAnywhere(self: *const Project, address: u64) ?Target {
        if (self.targetByLocation(address, null)) |target| return target;
        for (self.libraries, 0..) |*library, index| {
            for (library.symbols) |*symbol| {
                if (symbol.address == address) return targetOf(symbol, index);
            }
        }
        return null;
    }

    pub fn pathForLibrary(self: *const Project, library_index: ?usize) []const u8 {
        if (library_index) |index| {
            if (index < self.libraries.len) return self.libraries[index].path;
        }
        return self.binary_path;
    }

    pub fn assemblyPath(self: *const Project, target: Target) []const u8 {
        return self.pathForLibrary(target.library_index);
    }

    /// Nearest symbol whose extent contains `address`; `library_index` scopes
    /// the search to the file a cross-reference was found in before falling
    /// back to every namespace. Used to turn a call site address into a jump.
    pub fn symbolContaining(self: *const Project, address: u64, library_index: ?usize) ?Target {
        if (library_index) |index| {
            if (index < self.libraries.len) {
                if (containingIn(self.libraries[index].symbols, address, index)) |target| return target;
            }
        }
        if (containingIn(self.app_symbols, address, null)) |target| return target;
        for (self.libraries, 0..) |*library, index| {
            if (library_index != null and library_index.? == index) continue;
            if (containingIn(library.symbols, address, index)) |target| return target;
        }
        return null;
    }
};

fn containingIn(symbols: []const Symbol, address: u64, library_index: ?usize) ?Target {
    var best: ?Target = null;
    var best_address: u64 = 0;
    for (symbols) |*symbol| {
        if (address < symbol.address) continue;
        if (address - symbol.address >= instructionExtent(symbol.size)) continue;
        if (best == null or symbol.address >= best_address) {
            best = targetOf(symbol, library_index);
            best_address = symbol.address;
        }
    }
    return best;
}

pub fn targetOf(symbol: *const Symbol, library_index: ?usize) Target {
    return .{
        .raw_name = symbol.raw_name,
        .display_name = symbol.display_name,
        .address = symbol.address,
        .size = symbol.size,
        .library_index = library_index,
    };
}

fn findIn(
    symbols: []const Symbol,
    library_index: ?usize,
    query: []const u8,
    address_query: ?u64,
    case_sensitive: bool,
    substring: bool,
) ?Target {
    for (symbols) |*symbol| {
        if (address_query) |address| {
            if (symbol.address == address) return targetOf(symbol, library_index);
            if (symbol.size != 0 and address >= symbol.address and address - symbol.address < symbol.size)
                return targetOf(symbol, library_index);
        }
        const hit = if (case_sensitive)
            namesEqual(symbol.display_name, query) or namesEqual(symbol.raw_name, query)
        else if (substring)
            containsIgnoreCase(symbol.display_name, query) or containsIgnoreCase(symbol.raw_name, query)
        else
            namesEqualIgnoreCase(symbol.display_name, query) or namesEqualIgnoreCase(symbol.raw_name, query);
        if (hit) return targetOf(symbol, library_index);
    }
    return null;
}

/// Versioned dynamic symbols (`printf@@GLIBC_2.2.5`) match their plain name.
fn baseName(name: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, name, '@')) |at| return name[0..at];
    return name;
}
fn namesEqual(name: []const u8, query: []const u8) bool {
    return std.mem.eql(u8, name, query) or std.mem.eql(u8, baseName(name), query);
}
fn namesEqualIgnoreCase(name: []const u8, query: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, query) or std.ascii.eqlIgnoreCase(baseName(name), query);
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// `0x1234`, `1234h` and bare hex all mean an address; a decimal-looking
/// query is also accepted as hex when it contains a-f.
pub fn parseHexAddress(text: []const u8) ?u64 {
    var value = text;
    if (std.mem.startsWith(u8, value, "0x") or std.mem.startsWith(u8, value, "0X"))
        value = value[2..];
    if (value.len == 0 or value.len > 16) return null;
    for (value) |ch| if (!std.ascii.isHex(ch)) return null;
    return std.fmt.parseInt(u64, value, 16) catch null;
}

fn isFunctionType(ch: u8) bool {
    return switch (ch) {
        'T', 't', 'W', 'w', 'i', 'I' => true,
        else => false,
    };
}

/// One `nm -S -n -C` row, or null for undefined/data/version lines.
const NmRow = struct { address: u64, size: u64, name: []const u8 };

fn parseNmRow(line: []const u8) ?NmRow {
    var i: usize = 0;
    while (i < line.len and std.ascii.isWhitespace(line[i])) : (i += 1) {}
    const address_start = i;
    while (i < line.len and !std.ascii.isWhitespace(line[i])) : (i += 1) {}
    const address = std.fmt.parseInt(u64, line[address_start..i], 16) catch return null;
    while (i < line.len and std.ascii.isWhitespace(line[i])) : (i += 1) {}
    const token_start = i;
    while (i < line.len and !std.ascii.isWhitespace(line[i])) : (i += 1) {}
    const token = line[token_start..i];
    if (token.len == 0) return null;
    var size: u64 = 0;
    var kind: u8 = 0;
    if (token.len == 1 and isFunctionType(token[0])) {
        kind = token[0];
    } else {
        size = std.fmt.parseInt(u64, token, 16) catch return null;
        while (i < line.len and std.ascii.isWhitespace(line[i])) : (i += 1) {}
        if (i >= line.len) return null;
        kind = line[i];
        i += 1;
    }
    if (!isFunctionType(kind) or address == 0) return null;
    while (i < line.len and std.ascii.isWhitespace(line[i])) : (i += 1) {}
    if (i >= line.len) return null;
    const name = std.mem.trimEnd(u8, line[i..], " \t\r");
    if (name.len == 0 or std.mem.endsWith(u8, name, "$plt")) return null;
    return .{ .address = address, .size = size, .name = name };
}

pub fn parseNm(allocator: std.mem.Allocator, output: []const u8) ![]Symbol {
    return parseNmLimit(allocator, output, max_symbols);
}

pub fn parseNmLimit(allocator: std.mem.Allocator, output: []const u8, limit: usize) ![]Symbol {
    var symbols: std.ArrayList(Symbol) = .empty;
    errdefer {
        for (symbols.items) |*symbol| symbol.deinit(allocator);
        symbols.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const row = parseNmRow(line) orelse continue;
        if (symbols.items.len >= limit) break;
        const raw = try allocator.dupe(u8, row.name);
        errdefer allocator.free(raw);
        try symbols.append(allocator, .{
            .raw_name = raw,
            .display_name = try allocator.dupe(u8, row.name),
            .address = row.address,
            .size = row.size,
        });
    }
    return symbols.toOwnedSlice(allocator);
}

/// Direct `call` targets in objdump output. Stripped ELF files have no symbol
/// table, but a call target is still a valid function entry; this is the
/// minimum useful function recovery for the prototype. Indirect calls are
/// skipped; jumps are not treated as entries because most target local blocks.
pub fn parseObjdumpCallTargets(allocator: std.mem.Allocator, output: []const u8) ![]u64 {
    var targets: std.ArrayList(u64) = .empty;
    errdefer targets.deinit(allocator);
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw_line| {
        if (raw_line.len == 0 or !std.ascii.isWhitespace(raw_line[0])) continue;
        const colon = std.mem.indexOfScalar(u8, raw_line, ':') orelse continue;
        const text = std.mem.trimStart(u8, raw_line[colon + 1 ..], " \t");
        const mnemonics = [_][]const u8{ "call ", "callq ", "bl " };
        var rest: ?[]const u8 = null;
        for (mnemonics) |mnemonic| {
            if (std.mem.startsWith(u8, text, mnemonic)) {
                rest = text[mnemonic.len..];
                break;
            }
        }
        const operand = std.mem.trimStart(u8, rest orelse continue, " \t");
        if (operand.len == 0 or operand[0] == '*') continue;
        var end: usize = 0;
        while (end < operand.len and std.ascii.isHex(operand[end])) : (end += 1) {}
        if (end == 0) continue;
        const address = std.fmt.parseInt(u64, operand[0..end], 16) catch continue;
        if (address != 0) try targets.append(allocator, address);
    }
    std.mem.sort(u64, targets.items, {}, std.sort.asc(u64));
    return targets.toOwnedSlice(allocator);
}

/// Function list for a stripped file: objdump labels and dynamic symbols when
/// present, plus `sub_<address>` entries from direct branches. Sizes are
/// clamped to the next discovered start so an inserted synthetic function
/// cannot make an earlier header overlap it.
pub fn discoverStrippedFunctions(
    allocator: std.mem.Allocator,
    output: []const u8,
    dynamic_symbols: []Symbol,
    headers: []FunctionHeader,
) ![]Symbol {
    var base = try joinSymbols(allocator, dynamic_symbols, headers);
    errdefer {
        for (base) |*symbol| symbol.deinit(allocator);
        allocator.free(base);
    }
    const targets = try parseObjdumpCallTargets(allocator, output);
    defer allocator.free(targets);

    var list: std.ArrayList(Symbol) = .empty;
    errdefer {
        for (list.items) |*symbol| symbol.deinit(allocator);
        list.deinit(allocator);
    }
    var addresses = std.AutoHashMap(u64, void).init(allocator);
    defer addresses.deinit();
    for (base) |*symbol| {
        try addresses.put(symbol.address, {});
        try list.append(allocator, symbol.*);
        symbol.* = .{ .raw_name = &.{}, .display_name = &.{}, .address = 0, .size = 0 };
    }
    allocator.free(base);
    base = &.{};

    for (targets) |address| {
        if (addresses.contains(address)) continue;
        var inside = false;
        for (list.items) |symbol| {
            if (symbol.size != 0 and address > symbol.address and address - symbol.address < symbol.size) {
                inside = true;
                break;
            }
        }
        if (inside) continue;
        if (list.items.len >= max_symbols) break;
        const name = try std.fmt.allocPrint(allocator, "sub_{x}", .{address});
        errdefer allocator.free(name);
        const display = try allocator.dupe(u8, name);
        errdefer allocator.free(display);
        try list.append(allocator, .{
            .raw_name = name,
            .display_name = display,
            .address = address,
        });
        try addresses.put(address, {});
    }
    std.mem.sort(Symbol, list.items, {}, struct {
        fn lessThan(_: void, a: Symbol, b: Symbol) bool {
            return a.address < b.address;
        }
    }.lessThan);
    for (list.items, 0..) |*symbol, index| {
        if (index + 1 < list.items.len) {
            const next = list.items[index + 1].address;
            if (next > symbol.address and (symbol.size == 0 or symbol.size > next - symbol.address))
                symbol.size = next - symbol.address;
        } else if (symbol.size == 0) {
            symbol.size = default_unknown_size;
        }
    }
    return list.toOwnedSlice(allocator);
}

pub const FunctionHeader = struct { address: u64, name: []u8 };

/// Function labels from `objdump -d -C --no-show-raw-insn`. Instruction lines
/// are indented, so only column-0 `<...>:` headers are considered; this also
/// finds names in binaries whose `.symtab` nm refuses to read.
pub fn parseObjdumpHeaders(allocator: std.mem.Allocator, output: []const u8) ![]FunctionHeader {
    var headers: std.ArrayList(FunctionHeader) = .empty;
    errdefer {
        for (headers.items) |header| allocator.free(header.name);
        headers.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or std.ascii.isWhitespace(line[0])) continue;
        var i: usize = 0;
        while (i < line.len and std.ascii.isHex(line[i])) : (i += 1) {}
        if (i == 0 or i >= line.len or !std.ascii.isWhitespace(line[i])) continue;
        const address = std.fmt.parseInt(u64, line[0..i], 16) catch continue;
        while (i < line.len and std.ascii.isWhitespace(line[i])) : (i += 1) {}
        if (i >= line.len or line[i] != '<') continue;
        const open = i + 1;
        const close = std.mem.lastIndexOf(u8, line, ">:") orelse continue;
        if (close <= open) continue;
        const name = line[open..close];
        if (name.len == 0 or name[0] == '.') continue;
        if (std.mem.endsWith(u8, name, "@plt")) continue;
        if (headers.items.len >= max_symbols) break;
        try headers.append(allocator, .{ .address = address, .name = try allocator.dupe(u8, name) });
    }
    return headers.toOwnedSlice(allocator);
}

fn headerLessThan(_: void, a: FunctionHeader, b: FunctionHeader) bool {
    if (a.address != b.address) return a.address < b.address;
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Merges nm rows with objdump headers. nm is authoritative for aliases and
/// symbol sizes; objdump fills in stripped binaries. Duplicate addresses keep
/// the nm name. Sizes of headers with no nm row are derived from the next
/// function start (or a bounded fallback for the last function in a section).
pub fn joinSymbols(
    allocator: std.mem.Allocator,
    nm_symbols: []Symbol,
    headers: []FunctionHeader,
) ![]Symbol {
    std.mem.sort(FunctionHeader, headers, {}, headerLessThan);
    var out: std.ArrayList(Symbol) = .empty;
    errdefer {
        for (out.items) |*symbol| symbol.deinit(allocator);
        out.deinit(allocator);
    }
    var nm_addresses = std.AutoHashMap(u64, void).init(allocator);
    defer nm_addresses.deinit();
    for (nm_symbols) |*symbol| {
        try nm_addresses.put(symbol.address, {});
        try out.append(allocator, symbol.*);
        // Ownership moves to `out`; zero the source so its caller's slice
        // deinit remains harmless.
        symbol.* = .{ .raw_name = &.{}, .display_name = &.{}, .address = 0, .size = 0 };
    }
    for (headers) |header| {
        if (nm_addresses.contains(header.address)) continue;
        const raw = try allocator.dupe(u8, header.name);
        errdefer allocator.free(raw);
        try out.append(allocator, .{
            .raw_name = raw,
            .display_name = try allocator.dupe(u8, header.name),
            .address = header.address,
        });
    }
    std.mem.sort(Symbol, out.items, {}, struct {
        fn lessThan(_: void, a: Symbol, b: Symbol) bool {
            return a.address < b.address;
        }
    }.lessThan);
    for (out.items, 0..) |*symbol, i| {
        if (symbol.size != 0) continue;
        if (i + 1 < out.items.len and out.items[i + 1].address > symbol.address) {
            symbol.size = out.items[i + 1].address - symbol.address;
        } else {
            symbol.size = default_unknown_size;
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn parseObjdumpInstructions(allocator: std.mem.Allocator, output: []const u8) ![]AsmLine {
    var lines: std.ArrayList(AsmLine) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line.text);
        lines.deinit(allocator);
    }
    var input = std.mem.splitScalar(u8, output, '\n');
    while (input.next()) |raw_line| {
        if (raw_line.len == 0 or !std.ascii.isWhitespace(raw_line[0])) continue;
        var i: usize = 0;
        while (i < raw_line.len and std.ascii.isWhitespace(raw_line[i])) : (i += 1) {}
        const address_start = i;
        while (i < raw_line.len and std.ascii.isHex(raw_line[i])) : (i += 1) {}
        if (i == address_start or i >= raw_line.len or raw_line[i] != ':') continue;
        const address = std.fmt.parseInt(u64, raw_line[address_start..i], 16) catch continue;
        const text = std.mem.trim(u8, raw_line[i + 1 ..], " \t\r");
        if (text.len == 0) continue;
        if (text[0] == '<' and std.mem.endsWith(u8, text, ">:")) continue;
        try lines.append(allocator, .{ .address = address, .text = try allocator.dupe(u8, text) });
    }
    return lines.toOwnedSlice(allocator);
}

pub const LibraryPath = struct { name: []u8, path: []u8 };

pub const max_strings: usize = 100_000;

/// The slice of an ELF section header needed to turn a file offset (what
/// `strings -t x` prints) into the virtual address objdump uses.
pub const Section = struct { address: u64, offset: u64, size: u64, alloc: bool };

/// First `PT_LOAD` virtual address from `readelf -l -W`; zero for PIE and
/// shared objects, the link address for a non-PIE executable.
pub fn parseImageBase(output: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimStart(u8, raw_line, " \t");
        if (!std.mem.startsWith(u8, line, "LOAD")) continue;
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next() orelse continue; // type
        _ = fields.next() orelse continue; // offset
        // readelf prints program-header addresses with a `0x` prefix.
        return std.fmt.parseInt(u64, fields.next() orelse continue, 0) catch null;
    }
    return null;
}

/// `readelf -S -W` rows. The wide form keeps one section per line, so columns
/// are stable; lines that are not section rows fail the hex fields.
pub fn parseSections(allocator: std.mem.Allocator, output: []const u8) ![]Section {
    var out: std.ArrayList(Section) = .empty;
    errdefer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] != '[') continue;
        const close = std.mem.indexOfScalar(u8, line, ']') orelse continue;
        var fields = std.mem.tokenizeAny(u8, line[close + 1 ..], " \t");
        _ = fields.next() orelse continue; // name
        _ = fields.next() orelse continue; // type
        const address = std.fmt.parseInt(u64, fields.next() orelse continue, 16) catch continue;
        const offset = std.fmt.parseInt(u64, fields.next() orelse continue, 16) catch continue;
        const size = std.fmt.parseInt(u64, fields.next() orelse continue, 16) catch continue;
        _ = fields.next() orelse continue; // entry size
        // A section without flags shifts the flag column into the next one;
        // only allocated sections matter here and they always print one.
        const flags = fields.next() orelse "";
        try out.append(allocator, .{
            .address = address,
            .offset = offset,
            .size = size,
            .alloc = std.mem.indexOfScalar(u8, flags, 'A') != null,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// `strings -a -t x` rows: file offset, one space, then the text. Only strings
/// inside loaded sections are kept, because those are the only ones with an
/// address the disassembly pane can show. Without a section table the raw file
/// offset is the best available address (correct for flat/non-PIE images).
pub fn parseStrings(allocator: std.mem.Allocator, output: []const u8, sections: []const Section) ![]StringEntry {
    var out: std.ArrayList(StringEntry) = .empty;
    errdefer {
        for (out.items) |*entry| entry.deinit(allocator);
        out.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw_line| {
        if (out.items.len >= max_strings) break;
        const line = std.mem.trimStart(u8, raw_line, " \t");
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const file_offset = std.fmt.parseInt(u64, line[0..space], 16) catch continue;
        const text = std.mem.trimEnd(u8, line[space + 1 ..], "\r");
        if (text.len == 0) continue;
        const address = if (sections.len == 0)
            file_offset
        else
            sectionAddress(sections, file_offset) orelse continue;
        try out.append(allocator, .{
            .address = address,
            .text = try allocator.dupe(u8, text),
        });
    }
    return out.toOwnedSlice(allocator);
}

fn sectionAddress(sections: []const Section, file_offset: u64) ?u64 {
    for (sections) |section| {
        if (!section.alloc or section.size == 0) continue;
        if (file_offset >= section.offset and file_offset - section.offset < section.size)
            return std.math.add(u64, section.address, file_offset - section.offset) catch null;
    }
    return null;
}

/// `Shared library: [libc.so.6]` rows from `readelf -d`. This inspects the
/// binary instead of asking `ldd`, which can execute a crafted target.
pub fn parseReadelfNeeded(allocator: std.mem.Allocator, output: []const u8) ![]LibraryPath {
    var libs: std.ArrayList(LibraryPath) = .empty;
    errdefer {
        for (libs.items) |lib| {
            allocator.free(lib.name);
            allocator.free(lib.path);
        }
        libs.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const marker = "Shared library: [";
        const start = std.mem.indexOf(u8, line, marker) orelse continue;
        const name_start = start + marker.len;
        const close = std.mem.indexOfScalarPos(u8, line, name_start, ']') orelse continue;
        if (close == name_start) continue;
        const name = line[name_start..close];
        var duplicate = false;
        for (libs.items) |existing| {
            if (std.mem.eql(u8, existing.name, name)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;
        try libs.append(allocator, .{
            .name = try allocator.dupe(u8, name),
            .path = try allocator.dupe(u8, name),
        });
    }
    return libs.toOwnedSlice(allocator);
}

/// `ldconfig -p`: `libc.so.6 (libc6,x86-64) => /usr/lib/libc.so.6`.
/// Resolution never runs the analysed binary.
pub fn parseLdconfig(allocator: std.mem.Allocator, output: []const u8) ![]LibraryPath {
    var libs: std.ArrayList(LibraryPath) = .empty;
    errdefer {
        for (libs.items) |lib| {
            allocator.free(lib.name);
            allocator.free(lib.path);
        }
        libs.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const arrow = std.mem.indexOf(u8, line, "=>") orelse continue;
        const before = std.mem.trim(u8, line[0..arrow], " \t");
        const space = std.mem.indexOfAny(u8, before, " \t") orelse before.len;
        const soname = before[0..space];
        const path = std.mem.trim(u8, line[arrow + 2 ..], " \t\r");
        if (soname.len == 0 or path.len == 0 or path[0] != '/') continue;
        try libs.append(allocator, .{
            .name = try allocator.dupe(u8, soname),
            .path = try allocator.dupe(u8, path),
        });
    }
    return libs.toOwnedSlice(allocator);
}

/// `libc.so.6` → `libc`, `libSDL3.so.0` → `libSDL3`; keeps other names whole.
pub fn libraryShortName(basename: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, basename, "lib")) return basename;
    if (std.mem.indexOf(u8, basename, ".so")) |dot| return basename[0..dot];
    return basename;
}

/// r2ghidra names globals/functions with radare2 flag prefixes; the decompiler
/// pane reads better without them when no analysed symbol owns the address.
pub fn stripSymbolPrefix(name: []const u8) []const u8 {
    const prefixes = [_][]const u8{ "sym.", "fcn.", "obj.", "loc.", "imp.", "reloc." };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return name[prefix.len..];
    }
    return name;
}

pub fn formatAddress(buf: []u8, address: u64) []const u8 {
    return std.fmt.bufPrint(buf, "0x{x:0>8}", .{address}) catch buf[0..0];
}

/// One visited location. A rename can change display order but never identity:
/// navigation uses the raw name, address and library index.
pub const Jump = struct {
    raw_name: []u8,
    address: u64,
    size: u64,
    library_index: ?usize,
    /// Decompiler line and token the user was on when leaving this function.
    decomp_line: ?usize = null,
    decomp_annotation: ?usize = null,

    fn deinit(self: *Jump, allocator: std.mem.Allocator) void {
        allocator.free(self.raw_name);
    }
};

pub const History = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Jump) = .empty,
    index: usize = 0,

    pub fn init(allocator: std.mem.Allocator) History {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *History) void {
        for (self.items.items) |*jump| jump.deinit(self.allocator);
        self.items.deinit(self.allocator);
    }

    pub fn clear(self: *History) void {
        for (self.items.items) |*jump| jump.deinit(self.allocator);
        self.items.clearRetainingCapacity();
        self.index = 0;
    }

    /// Records a jump, truncating forward history (vim jumplist semantics for
    /// a browser-like back/forward stack).
    pub fn record(self: *History, target: Target) !void {
        if (self.items.items.len != 0) {
            const current = self.items.items[self.index];
            if (current.address == target.address and current.library_index == target.library_index) return;
        }
        while (self.items.items.len > self.index + 1) {
            const removed = self.items.pop().?;
            var jump = removed;
            jump.deinit(self.allocator);
        }
        try self.items.append(self.allocator, .{
            .raw_name = try self.allocator.dupe(u8, target.raw_name),
            .address = target.address,
            .size = target.size,
            .library_index = target.library_index,
        });
        self.index = self.items.items.len - 1;
    }

    /// Remembers where the decompiler cursor was in the entry being left, so
    /// back/forward restores the clicked line instead of the function top.
    pub fn updatePosition(self: *History, line: ?usize, annotation: ?usize) void {
        if (self.items.items.len == 0) return;
        self.items.items[self.index].decomp_line = line;
        self.items.items[self.index].decomp_annotation = annotation;
    }

    pub fn previous(self: *History) ?Jump {
        if (self.index == 0) return null;
        self.index -= 1;
        return self.items.items[self.index];
    }

    pub fn next(self: *History) ?Jump {
        if (self.index + 1 >= self.items.items.len) return null;
        self.index += 1;
        return self.items.items[self.index];
    }
};

const testing = std.testing;

test "nm rows preserve C++ names with spaces and optional sizes" {
    const output =
        \\0000000000001139 0000000000000014 T main
        \\000000000000114d T helper
        \\                 U puts
        \\0000000000001160 0000000000000025 T std::vector<int>::push_back(int const&)
    ;
    const symbols = try parseNm(testing.allocator, output);
    defer {
        for (symbols) |*symbol| symbol.deinit(testing.allocator);
        testing.allocator.free(symbols);
    }
    try testing.expectEqual(@as(usize, 3), symbols.len);
    try testing.expectEqual(@as(u64, 0x1139), symbols[0].address);
    try testing.expectEqual(@as(u64, 0x14), symbols[0].size);
    try testing.expectEqualStrings("main", symbols[0].raw_name);
    try testing.expectEqual(@as(u64, 0), symbols[1].size);
    try testing.expectEqualStrings("std::vector<int>::push_back(int const&)", symbols[2].raw_name);
}

test "objdump headers survive operators containing '>' and skip PLT rows" {
    const output =
        \\0000000000001000 <main>:
        \\    1000:    push %rbp
        \\0000000000001020 <foo::operator>(foo const&)>:
        \\    1020:    ret
        \\0000000000001040 <puts@plt>:
        \\    1040:    jmp *0x2f(%rip)
    ;
    const headers = try parseObjdumpHeaders(testing.allocator, output);
    defer {
        for (headers) |header| testing.allocator.free(header.name);
        testing.allocator.free(headers);
    }
    try testing.expectEqual(@as(usize, 2), headers.len);
    try testing.expectEqualStrings("main", headers[0].name);
    try testing.expectEqualStrings("foo::operator>(foo const&)", headers[1].name);
}

test "instruction parser drops headers and keeps addresses" {
    const output =
        \\/bin/x:     file format elf64-x86-64
        \\
        \\0000000000001000 <main>:
        \\    1000:    endbr64
        \\    1004:    lea 0x10(%rip),%rax
    ;
    const lines = try parseObjdumpInstructions(testing.allocator, output);
    defer {
        for (lines) |line| testing.allocator.free(line.text);
        testing.allocator.free(lines);
    }
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqual(@as(u64, 0x1000), lines[0].address);
    try testing.expectEqualStrings("endbr64", lines[0].text);
    try testing.expectEqualStrings("lea 0x10(%rip),%rax", lines[1].text);
}

test "strings map file offsets to loaded section addresses" {
    const sections_output =
        \\Section Headers:
        \\  [Nr] Name              Type            Address          Off    Size   ES Flg Lk Inf Al
        \\  [ 0]                   NULL            0000000000000000 000000 000000 00      0   0  0
        \\  [ 1] .rodata           PROGBITS        0000000000002000 002000 000100 00   A  0   0  8
        \\  [ 2] .debug_str        PROGBITS        0000000000000000 004000 000100 01  MS  0   0  1
    ;
    const sections = try parseSections(testing.allocator, sections_output);
    defer testing.allocator.free(sections);
    try testing.expectEqual(@as(usize, 3), sections.len);
    try testing.expect(sections[1].alloc);
    try testing.expect(!sections[2].alloc);

    const strings_output =
        \\   2010 hello-world
        \\   4010 debug-only
        \\   9999 outside-every-section
    ;
    const strings = try parseStrings(testing.allocator, strings_output, sections);
    defer {
        for (strings) |*entry| entry.deinit(testing.allocator);
        testing.allocator.free(strings);
    }
    try testing.expectEqual(@as(usize, 1), strings.len);
    try testing.expectEqual(@as(u64, 0x2010), strings[0].address);
    try testing.expectEqualStrings("hello-world", strings[0].text);
}

test "program headers give the image base for relative address copies" {
    const headers =
        \\Program Headers:
        \\  Type           Offset   VirtAddr           PhysAddr           FileSiz  MemSiz   Flg Align
        \\  PHDR           0x000040 0x0000000000000040 0x0000000000000040 0x0002d8 0x0002d8 R   0x8
        \\  LOAD           0x000000 0x0000000001000000 0x0000000001000000 0x000aac 0x000aac R   0x1000
        \\  LOAD           0x000ab0 0x0000000001001ab0 0x0000000001001ab0 0x0006b0 0x0006b0 R E 0x1000
    ;
    try testing.expectEqual(@as(?u64, 0x1000000), parseImageBase(headers));
    try testing.expectEqual(@as(?u64, null), parseImageBase("no program headers"));
}

test "readelf NEEDED names and ldconfig paths resolve without executing the binary" {
    const needed = try parseReadelfNeeded(testing.allocator,
        \\ 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
        \\ 0x0000000000000001 (NEEDED)             Shared library: [libm.so.6]
        \\ 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
    );
    defer {
        for (needed) |lib| {
            testing.allocator.free(lib.name);
            testing.allocator.free(lib.path);
        }
        testing.allocator.free(needed);
    }
    try testing.expectEqual(@as(usize, 2), needed.len);
    try testing.expectEqualStrings("libc.so.6", needed[0].name);
    const cache = try parseLdconfig(testing.allocator,
        \\    libm.so.6 (libc6,x86-64) => /usr/lib/libm.so.6
        \\    libc.so.6 (libc6,x86-64) => /usr/lib/libc.so.6
    );
    defer {
        for (cache) |lib| {
            testing.allocator.free(lib.name);
            testing.allocator.free(lib.path);
        }
        testing.allocator.free(cache);
    }
    try testing.expectEqual(@as(usize, 2), cache.len);
    try testing.expectEqualStrings("libc.so.6", cache[1].name);
    try testing.expectEqualStrings("/usr/lib/libc.so.6", cache[1].path);
}

test "rename updates every alias and jump history survives forward truncation" {
    var project = try Project.init(testing.allocator, "/bin/demo");
    defer project.deinit();
    const app = try testing.allocator.alloc(Symbol, 1);
    app[0] = .{
        .raw_name = try testing.allocator.dupe(u8, "sub_401000"),
        .display_name = try testing.allocator.dupe(u8, "sub_401000"),
        .address = 0x401000,
        .size = 0x20,
    };
    project.adopt(app, &.{});
    try testing.expect(try project.rename("sub_401000", "inspect_packet"));
    try testing.expectEqualStrings("inspect_packet", project.app_symbols[0].display_name);
    const target = project.findSymbol("inspect_packet").?;
    try testing.expectEqual(@as(u64, 0x401000), target.address);
    try testing.expectEqualStrings("sub_401000", target.raw_name);

    var history = History.init(testing.allocator);
    defer history.deinit();
    try history.record(target);
    try history.record(.{ .raw_name = "main", .display_name = "main", .address = 0x401100, .size = 0x10, .library_index = null });
    try testing.expectEqual(@as(u64, 0x401000), history.previous().?.address);
    try testing.expectEqual(@as(u64, 0x401100), history.next().?.address);
    try testing.expect(history.next() == null);
}

test "address lookup accepts 0x and bare hex, not names" {
    try testing.expectEqual(@as(?u64, 0x401000), parseHexAddress("0x401000"));
    try testing.expectEqual(@as(?u64, 0x401000), parseHexAddress("401000"));
    try testing.expectEqual(@as(?u64, 0xdead), parseHexAddress("dead"));
    try testing.expectEqual(@as(?u64, null), parseHexAddress("main"));
}

fn testSymbol(allocator: std.mem.Allocator, raw: []const u8, address: u64, size: u64) !Symbol {
    return .{
        .raw_name = try allocator.dupe(u8, raw),
        .display_name = try allocator.dupe(u8, raw),
        .address = address,
        .size = size,
    };
}

fn freeTestSymbols(allocator: std.mem.Allocator, symbols: []Symbol) void {
    for (symbols) |*symbol| symbol.deinit(allocator);
    allocator.free(symbols);
}

test "nm parser accepts weak/ifunc/versioned functions and rejects PLT stubs" {
    const output =
        \\0000000000001000 0000000000000010 T packet_parse
        \\0000000000001010 0000000000000008 W weak_helper
        \\0000000000001018 0000000000000008 i resolver
        \\0000000000001020 0000000000000004 T printf@@GLIBC_2.2.5
        \\0000000000001030 0000000000000004 T printf$plt
        \\0000000000001040 0000000000000008 D data_object
        \\0000000000001050 0000000000000008 U missing_import
    ;
    const symbols = try parseNm(testing.allocator, output);
    defer freeTestSymbols(testing.allocator, symbols);
    try testing.expectEqual(@as(usize, 4), symbols.len);
    try testing.expectEqualStrings("packet_parse", symbols[0].raw_name);
    try testing.expectEqualStrings("weak_helper", symbols[1].raw_name);
    try testing.expectEqualStrings("resolver", symbols[2].raw_name);
    try testing.expectEqualStrings("printf@@GLIBC_2.2.5", symbols[3].raw_name);
}

test "nm limit stops before pathological symbol tables" {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(testing.allocator);
    var line_buffer: [64]u8 = undefined;
    for (0..20) |i| {
        const line = try std.fmt.bufPrint(&line_buffer, "{x:0>8} 00000001 T fn_{d}\n", .{ 0x1000 + i * 4, i });
        try output.appendSlice(testing.allocator, line);
    }
    const symbols = try parseNmLimit(testing.allocator, output.items, 7);
    defer freeTestSymbols(testing.allocator, symbols);
    try testing.expectEqual(@as(usize, 7), symbols.len);
    try testing.expectEqualStrings("fn_6", symbols[6].raw_name);
}

test "joinSymbols gives nm sizes priority and derives missing header extents" {
    const nm = try testing.allocator.alloc(Symbol, 2);
    nm[0] = try testSymbol(testing.allocator, "main", 0x1000, 0x20);
    nm[1] = try testSymbol(testing.allocator, "main_alias", 0x1000, 0x20);
    const headers = try testing.allocator.alloc(FunctionHeader, 2);
    headers[0] = .{ .address = 0x1000, .name = try testing.allocator.dupe(u8, "objdump_main") };
    headers[1] = .{ .address = 0x1040, .name = try testing.allocator.dupe(u8, "stripped_fn") };
    defer {
        for (headers) |header| testing.allocator.free(header.name);
        testing.allocator.free(headers);
    }
    const joined = try joinSymbols(testing.allocator, nm, headers);
    defer {
        testing.allocator.free(nm);
        freeTestSymbols(testing.allocator, joined);
    }
    try testing.expectEqual(@as(usize, 3), joined.len);
    try testing.expectEqualStrings("main", joined[0].raw_name);
    try testing.expectEqualStrings("main_alias", joined[1].raw_name);
    try testing.expectEqual(@as(u64, 0x20), joined[0].size);
    try testing.expectEqual(@as(u64, 0x20), joined[1].size);
    try testing.expectEqualStrings("stripped_fn", joined[2].raw_name);
    try testing.expectEqual(default_unknown_size, joined[2].size);
}

test "call-target discovery finds direct x86 and arm branches, never indirect calls" {
    const output =
        \\0000000000001000 <main>:
        \\    1000: call 1100 <helper>
        \\    1004: call *%rax
        \\    1008: bl 1200 <other>
        \\    100c: jmp 1300 <tail>
        \\    1010: callq 1400 <again>
    ;
    const targets = try parseObjdumpCallTargets(testing.allocator, output);
    defer testing.allocator.free(targets);
    try testing.expectEqual(@as(usize, 3), targets.len);
    try testing.expectEqual(@as(u64, 0x1100), targets[0]);
    try testing.expectEqual(@as(u64, 0x1200), targets[1]);
    try testing.expectEqual(@as(u64, 0x1400), targets[2]);
}

test "stripped discovery synthesizes sub_ functions and respects known ranges" {
    const output =
        \\0000000000001000 <.text>:
        \\    1000: call 1100 <helper>
        \\    1005: call 1150 <inside_helper>
        \\    100a: call 1200 <other>
        \\    100f: call 1300 <named>
        \\0000000000001300 <named>:
        \\    1300: ret
    ;
    var dynamic = try testing.allocator.alloc(Symbol, 1);
    dynamic[0] = try testSymbol(testing.allocator, "helper", 0x1100, 0x100);
    const headers = try testing.allocator.alloc(FunctionHeader, 0);
    const discovered = try discoverStrippedFunctions(testing.allocator, output, dynamic, headers);
    defer {
        testing.allocator.free(dynamic);
        testing.allocator.free(headers);
        freeTestSymbols(testing.allocator, discovered);
    }
    try testing.expectEqual(@as(usize, 3), discovered.len);
    try testing.expectEqual(@as(u64, 0x1100), discovered[0].address);
    try testing.expectEqual(@as(u64, 0x100), discovered[0].size);
    try testing.expectEqualStrings("sub_1200", discovered[1].raw_name);
    try testing.expectEqual(@as(u64, 0x100), discovered[1].size);
    try testing.expectEqualStrings("sub_1300", discovered[2].raw_name);
    try testing.expectEqual(default_unknown_size, discovered[2].size);
}

test "readelf and ldconfig parsers reject malformed rows and dedupe sonames" {
    const needed = try parseReadelfNeeded(testing.allocator,
        \\ 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]
        \\ no bracket here
        \\ 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]
        \\ 0x0000000000000001 (NEEDED) Shared library: [libm.so.6]
    );
    defer {
        for (needed) |lib| {
            testing.allocator.free(lib.name);
            testing.allocator.free(lib.path);
        }
        testing.allocator.free(needed);
    }
    try testing.expectEqual(@as(usize, 2), needed.len);
    try testing.expectEqualStrings("libc.so.6", needed[0].name);
    const cache = try parseLdconfig(testing.allocator,
        \\2566 libs found in cache
        \\ libc.so.6 (libc6,x86-64) => /usr/lib/libc.so.6
        \\ bad row without arrow
        \\ libm.so.6 (libc6,x86-64) => relative/path.so
        \\ libz.so.1 (libc6,x86-64) => /usr/lib/libz.so.1
    );
    defer {
        for (cache) |lib| {
            testing.allocator.free(lib.name);
            testing.allocator.free(lib.path);
        }
        testing.allocator.free(cache);
    }
    try testing.expectEqual(@as(usize, 2), cache.len);
    try testing.expectEqualStrings("libc.so.6", cache[0].name);
    try testing.expectEqualStrings("/usr/lib/libz.so.1", cache[1].path);
}

test "library group names keep useful identity and trim soname versions" {
    const cases = [_]struct { input: []const u8, want: []const u8 }{
        .{ .input = "libc.so.6", .want = "libc" },
        .{ .input = "libm.so.6", .want = "libm" },
        .{ .input = "libSDL3.so.0.2.16", .want = "libSDL3" },
        .{ .input = "libstdc++.so.6", .want = "libstdc++" },
        .{ .input = "ld-linux-x86-64.so.2", .want = "ld-linux-x86-64.so.2" },
        .{ .input = "plugin", .want = "plugin" },
    };
    for (cases) |case| try testing.expectEqualStrings(case.want, libraryShortName(case.input));
}

test "findSymbol prefers exact app names, versioned library names, addresses and fixtures" {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();
    var app = try testing.allocator.alloc(Symbol, 3);
    app[0] = try testSymbol(testing.allocator, "printf_helper", 0x2000, 0x40);
    app[1] = try testSymbol(testing.allocator, "main", 0x2100, 0x80);
    app[2] = try testSymbol(testing.allocator, "CamelCase", 0x2200, 0x10);
    var lib_symbols = try testing.allocator.alloc(Symbol, 1);
    lib_symbols[0] = try testSymbol(testing.allocator, "printf@@GLIBC_2.2.5", 0x5000, 0x20);
    var libs = try testing.allocator.alloc(Library, 1);
    libs[0] = .{
        .name = try testing.allocator.dupe(u8, "libc"),
        .path = try testing.allocator.dupe(u8, "/lib/libc.so.6"),
        .symbols = lib_symbols,
    };
    project.adopt(app, libs);

    try testing.expectEqualStrings("main", project.findSymbol("main").?.display_name);
    try testing.expectEqualStrings("printf@@GLIBC_2.2.5", project.findSymbol("printf").?.display_name);
    try testing.expectEqual(@as(usize, 0), project.findSymbol("printf").?.library_index.?);
    try testing.expectEqualStrings("main", project.findSymbol("0x2150").?.display_name);
    try testing.expectEqualStrings("CamelCase", project.findSymbol("camelcase").?.display_name);
    try testing.expectEqualStrings("printf_helper", project.findSymbol("printf_").?.display_name);
    try testing.expect(project.findSymbol("no-such-symbol") == null);
    try testing.expect(project.findSymbol("   ") == null);
}

fn aliasProject() !Project {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    errdefer project.deinit();
    var app = try testing.allocator.alloc(Symbol, 2);
    app[0] = try testSymbol(testing.allocator, "sub_401000", 0x401000, 0x20);
    app[1] = try testSymbol(testing.allocator, "sub_401000_alias", 0x401000, 0x20);
    var lib_symbols = try testing.allocator.alloc(Symbol, 1);
    lib_symbols[0] = try testSymbol(testing.allocator, "sub_401000", 0x7000, 0x10);
    var libs = try testing.allocator.alloc(Library, 1);
    libs[0] = .{
        .name = try testing.allocator.dupe(u8, "libx"),
        .path = try testing.allocator.dupe(u8, "/x.so"),
        .symbols = lib_symbols,
    };
    project.adopt(app, libs);
    return project;
}

test "rename names one image's address, including aliases, and validates input" {
    var project = try aliasProject();
    defer project.deinit();
    try testing.expect(try project.rename("sub_401000", "inspect_packet"));
    try testing.expectEqualStrings("inspect_packet", project.app_symbols[0].display_name);
    try testing.expectEqualStrings("inspect_packet", project.app_symbols[1].display_name);
    // Same raw name in another image is a different function.
    try testing.expectEqualStrings("sub_401000", project.libraries[0].symbols[0].display_name);
    try testing.expectEqualStrings("inspect_packet", project.displayForAddress(0x401000, null).?);
    try testing.expect(!(try project.rename("missing", "x")));
    try testing.expect(!(try project.rename("inspect_packet", "")));
    const long_name = try testing.allocator.alloc(u8, 513);
    defer testing.allocator.free(long_name);
    @memset(long_name, 'x');
    try testing.expect(!(try project.rename("inspect_packet", long_name)));
    _ = try project.rename("sub_401000", "second_name");
    try testing.expectEqualStrings("second_name", project.app_symbols[0].display_name);
    try testing.expectEqual(@as(u32, 1), project.address_renames.count());
}

test "legacy raw-name renames resolve per image and keep unmatched names" {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();
    try project.putLegacyRename("sub_401000", "old_name");
    try project.putLegacyRename("gone_from_binary", "kept");
    var fresh = try aliasProject();
    defer fresh.deinit();
    project.adopt(fresh.app_symbols, fresh.libraries);
    fresh.app_symbols = &.{};
    fresh.libraries = &.{};
    for (project.app_symbols) |symbol| try testing.expectEqualStrings("old_name", symbol.display_name);
    try testing.expectEqualStrings("old_name", project.libraries[0].symbols[0].display_name);
    try testing.expectEqual(@as(u32, 2), project.address_renames.count());
    try testing.expectEqualStrings("kept", project.legacy_renames.get("gone_from_binary").?);
    try testing.expectEqual(@as(u32, 1), project.legacy_renames.count());
}

test "decompiler JSON maps source lines to addresses and applies overlay renames" {
    const json =
        \\{"code":"int main()\n{\n  int x;\n  x = helper();\n}\n","annotations":[
        \\{"start":4,"end":8,"type":"function_name","name":"sym.main","offset":4096},
        \\{"start":19,"end":20,"type":"local_variable","name":"x"},
        \\{"start":24,"end":25,"type":"local_variable","name":"x"},
        \\{"start":24,"end":34,"type":"offset","offset":4128},
        \\{"start":28,"end":34,"type":"function_name","name":"sym.helper","offset":4352}]}
    ;
    var decompilation = try parseDecompilation(testing.allocator, json);
    defer decompilation.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 6), decompilation.lineCount());
    const line = decompilation.lineRange(3).?;
    try testing.expectEqual(@as(usize, 22), line.start);
    try testing.expectEqual(@as(usize, 37), line.end);

    var addresses: std.ArrayList(u64) = .empty;
    defer addresses.deinit(testing.allocator);
    try decompilation.appendLineAddresses(testing.allocator, 3, &addresses);
    try testing.expectEqual(@as(usize, 2), addresses.items.len);
    try testing.expectEqual(@as(u64, 4128), addresses.items[0]);
    try testing.expectEqual(@as(u64, 4352), addresses.items[1]);
    try testing.expectEqual(@as(?usize, 3), decompilation.lineForAddress(4128));
    try testing.expectEqual(@as(?usize, 0), decompilation.lineForAddress(4096));
    try testing.expectEqual(@as(?usize, null), decompilation.lineForAddress(9999));
    try testing.expectEqual(@as(?u64, 4128), decompilation.lineAddress(3));
    try testing.expectEqual(@as(?u64, 4096), decompilation.lineAddress(0));

    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();
    var app = try testing.allocator.alloc(Symbol, 2);
    app[0] = try testSymbol(testing.allocator, "main", 4096, 0x20);
    app[1] = try testSymbol(testing.allocator, "helper", 4352, 0x20);
    project.adopt(app, &.{});
    project.setDecompilation(4096, decompilation);
    decompilation = .{};
    try project.putVariableRename(4096, "x", "count", null);
    try testing.expect(try project.rename("helper", "parse_packet"));
    const rendered = try project.renderDecompilation(testing.allocator, null);
    defer testing.allocator.free(rendered);
    try testing.expect(std.mem.indexOf(u8, rendered, "int main()") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "int count;") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "count = parse_packet();") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "helper") == null);

    // Compiler rejection is distinct from a missing plugin.
    try testing.expectError(error.NoFunction, parseDecompilation(testing.allocator, "{\"errors\":[\"No function\"]}"));
}

test "leading decompiler newlines are trimmed with their annotations" {
    const json =
        \\{"code":"\n\nint f(void)\n{\n  return 0;\n}\n","annotations":[
        \\{"start":2,"end":5,"type":"function_name","name":"sym.f","offset":4096},
        \\{"start":21,"end":22,"type":"constant_variable","name":"0"}]}
    ;
    var decompilation = try parseDecompilation(testing.allocator, json);
    defer decompilation.deinit(testing.allocator);
    try testing.expectEqualStrings("int f(void)", decompilation.code[0..11]);
    try testing.expect(std.mem.startsWith(u8, decompilation.code, "int f(void)"));
    try testing.expectEqual(@as(usize, 5), decompilation.lineCount());
    const first = decompilation.annotations[0];
    try testing.expectEqual(@as(usize, 0), first.start);
    try testing.expectEqual(@as(usize, 3), first.end);
    try testing.expectEqual(@as(?usize, 0), decompilation.lineForAddress(4096));
}

test "type renames substitute code words, not comments or strings, and re-edit in place" {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();
    try project.putTypeRename("undefined4", "int");
    var rendered: std.ArrayList(u8) = .empty;
    defer rendered.deinit(testing.allocator);
    try project.appendRenamedCode(
        testing.allocator,
        &rendered,
        "undefined4 value; // undefined4 here\nundefined4 next;\nchar *s = \"undefined4\";",
    );
    try testing.expectEqualStrings(
        "int value; // undefined4 here\nint next;\nchar *s = \"undefined4\";",
        rendered.items,
    );

    // Changing the displayed `int` updates the original overlay instead of
    // adding an unreachable second layer.
    try project.putTypeRename("int", "uint32_t");
    rendered.clearRetainingCapacity();
    try project.appendRenamedCode(testing.allocator, &rendered, "undefined4 value; int typed;");
    try testing.expectEqualStrings("uint32_t value; int typed;", rendered.items);
    try testing.expectEqualStrings("uint32_t", project.typeName("undefined4").?);
}

test "xref JSON parses radare2 rows, string addresses and duplicate rows" {
    const json =
        \\[{"from":4401,"type":"CALL","perm":"--x","opcode":"call sym.helper","fcn_addr":4392,"fcn_name":"main","refname":"sym.helper"},
        \\ {"from":"0x1130","type":"DATA","opcode":"lea rax, [global]","fcn_addr":"0x1128","fcn_name":"main"},
        \\ {"from":4401,"type":"CALL","opcode":"duplicate"},
        \\ {"nonsense":true}]
    ;
    const xrefs = try parseXrefs(testing.allocator, json);
    defer {
        for (xrefs) |xref| {
            var owned = xref;
            owned.deinit(testing.allocator);
        }
        testing.allocator.free(xrefs);
    }
    try testing.expectEqual(@as(usize, 2), xrefs.len);
    try testing.expectEqual(@as(u64, 0x1130), xrefs[0].from);
    try testing.expectEqualStrings("DATA", xrefs[0].kind);
    try testing.expectEqual(@as(?u64, 0x1128), xrefs[0].function_address);
    try testing.expectEqual(@as(u64, 4401), xrefs[1].from);
    try testing.expectEqualStrings("CALL", xrefs[1].kind);
    try testing.expectEqualStrings("call sym.helper", xrefs[1].opcode);
    try testing.expectEqualStrings("main", xrefs[1].function_name);
    try testing.expectEqual(@as(?u64, 4392), xrefs[1].function_address);
    try testing.expectError(error.InvalidXrefs, parseXrefs(testing.allocator, "{}"));
}

test "symbol containment finds the nearest enclosing function" {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();
    var app = try testing.allocator.alloc(Symbol, 2);
    app[0] = try testSymbol(testing.allocator, "main", 0x1000, 0x40);
    app[1] = try testSymbol(testing.allocator, "helper", 0x1050, 0x20);
    project.adopt(app, &.{});
    try testing.expectEqualStrings("main", project.symbolContaining(0x1010, null).?.display_name);
    try testing.expectEqualStrings("helper", project.symbolContaining(0x1060, null).?.display_name);
    try testing.expect(project.symbolContaining(0x2000, null) == null);
}

test "assembly relabel keeps lines while replacing only the display name" {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();
    const lines = try testing.allocator.alloc(AsmLine, 1);
    lines[0] = .{ .address = 0x1000, .text = try testing.allocator.dupe(u8, "ret") };
    try project.setAssembly("old_name", 0x1000, lines);
    try project.relabelAssembly("new_name");
    try testing.expectEqualStrings("new_name", project.assembly_label);
    try testing.expectEqual(@as(usize, 1), project.assembly.len);
    try testing.expectEqual(@as(u64, 0x1000), project.assembly_address);
}

test "revisiting a function restores its panes instead of refetching them" {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();

    var decompilation = try parseDecompilation(testing.allocator, "{\"code\":\"int f(void) { return 1; }\\n\"}");
    project.setDecompilation(0x1000, decompilation);
    decompilation = .{};
    const lines = try testing.allocator.alloc(AsmLine, 1);
    lines[0] = .{ .address = 0x1000, .text = try testing.allocator.dupe(u8, "ret") };
    try project.setAssembly("f", 0x1000, lines);

    const main = CodeLocation{ .address = 0x1000, .library = null };
    project.stashPanes(main);
    try testing.expect(project.decompilation == null);
    try testing.expectEqual(@as(usize, 0), project.assembly.len);

    // The same virtual address in a library is a different function.
    try testing.expect(!project.restoreDecompilation(.{ .address = 0x1000, .library = 0 }));
    try testing.expect(!(try project.restoreAssembly(.{ .address = 0x1000, .library = 0 }, "lib_f")));

    try testing.expect(project.restoreDecompilation(main));
    try testing.expectEqual(@as(u64, 0x1000), project.decompilation_address);
    try testing.expect(std.mem.indexOf(u8, project.decompilation.?.code, "return 1") != null);
    try testing.expect(try project.restoreAssembly(main, "renamed_f"));
    try testing.expectEqualStrings("renamed_f", project.assembly_label);
    try testing.expectEqual(@as(u64, 0x1000), project.assembly_address);
    try testing.expectEqual(@as(usize, 1), project.assembly.len);

    // A hit consumes the entry: the view owns the panes again.
    try testing.expect(!project.restoreDecompilation(main));
    try testing.expect(!(try project.restoreAssembly(main, "f")));
}

test "pane cache keeps the newest revisits and evicts the oldest" {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();
    for (0..max_cached_panes + 1) |index| {
        const address = 0x1000 + @as(u64, @intCast(index)) * 0x10;
        var decompilation = try parseDecompilation(testing.allocator, "{\"code\":\"int f(void) {}\\n\"}");
        project.setDecompilation(address, decompilation);
        decompilation = .{};
        project.stashDecompilation(.{ .address = address, .library = null });
    }
    try testing.expectEqual(max_cached_panes, project.decompilation_cache.items.len);
    try testing.expect(!project.restoreDecompilation(.{ .address = 0x1000, .library = null }));
    const newest = 0x1000 + @as(u64, @intCast(max_cached_panes)) * 0x10;
    try testing.expect(project.restoreDecompilation(.{ .address = newest, .library = null }));
}

test "jump history dedupes adjacent targets, truncates forward entries and clears" {
    var history = History.init(testing.allocator);
    defer history.deinit();
    const first = Target{ .raw_name = "a", .display_name = "a", .address = 0x10, .size = 4, .library_index = null };
    const second = Target{ .raw_name = "b", .display_name = "b", .address = 0x20, .size = 4, .library_index = null };
    try history.record(first);
    try history.record(first);
    try history.record(second);
    try testing.expectEqual(@as(usize, 2), history.items.items.len);
    try testing.expectEqual(@as(u64, 0x10), history.previous().?.address);
    try testing.expectEqual(@as(u64, 0x20), history.next().?.address);
    try testing.expect(history.next() == null);
    // Going back and jumping elsewhere truncates the old forward entry.
    _ = history.previous();
    try history.record(.{ .raw_name = "c", .display_name = "c", .address = 0x30, .size = 4, .library_index = null });
    try testing.expectEqual(@as(usize, 2), history.items.items.len);
    try testing.expectEqual(@as(u64, 0x30), history.items.items[1].address);
    try testing.expect(history.next() == null);
    history.clear();
    try testing.expectEqual(@as(usize, 0), history.items.items.len);
    try testing.expect(history.previous() == null);
}

test "jump history remembers the decompiler line of the entry being left" {
    var history = History.init(testing.allocator);
    defer history.deinit();
    try history.record(.{ .raw_name = "a", .display_name = "a", .address = 0x10, .size = 4, .library_index = null });
    try history.record(.{ .raw_name = "b", .display_name = "b", .address = 0x20, .size = 4, .library_index = null });
    history.updatePosition(7, 3);
    try testing.expectEqual(@as(?usize, 7), history.items.items[1].decomp_line);
    try testing.expectEqual(@as(?usize, 3), history.items.items[1].decomp_annotation);
    try testing.expectEqual(@as(?usize, null), history.previous().?.decomp_line);
    try testing.expectEqual(@as(?usize, 7), history.next().?.decomp_line);
}

test "address formatting and hex parsing cover wide and malformed values" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0xdeadbeef", formatAddress(&buf, 0xdeadbeef));
    try testing.expectEqual(@as(?u64, null), parseHexAddress("0x"));
    try testing.expectEqual(@as(?u64, null), parseHexAddress("1234567890abcdef0"));
    try testing.expectEqual(@as(?u64, null), parseHexAddress("dead beef"));
}

test "assembly allocation failure leaves pane and result ownership intact" {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();
    const original = try parseObjdumpInstructions(testing.allocator, " 1000: ret\n");
    try project.setAssembly("old", 0x1000, original);
    const incoming = try parseObjdumpInstructions(testing.allocator, " 2000: nop\n");
    defer project.freeAssemblyLines(incoming);
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    project.allocator = failing.allocator();
    const result = project.setAssembly("new", 0x2000, incoming);
    project.allocator = testing.allocator;
    try testing.expectError(error.OutOfMemory, result);
    try testing.expectEqualStrings("old", project.assembly_label);
    try testing.expectEqual(@as(u64, 0x1000), project.assembly_address);
    try testing.expectEqualStrings("ret", project.assembly[0].text);
}

test "persisted type originals restore exactly even when replacements overlap" {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();
    try project.restoreTypeRename("undefined4", "int");
    try project.restoreTypeRename("int", "long");
    try testing.expectEqualStrings("int", project.typeName("undefined4").?);
    try testing.expectEqualStrings("long", project.typeName("int").?);
    try project.putTypeRename(project.type_renames.getKey("int").?, "short");
    try testing.expectEqualStrings("short", project.typeName("int").?);
}

test "image scoped overlays survive portable metadata restoration" {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();
    const app = try testing.allocator.alloc(Symbol, 1);
    app[0] = try testSymbol(testing.allocator, "main_function", 0x1000, 0x20);
    const symbols = try testing.allocator.alloc(Symbol, 1);
    symbols[0] = try testSymbol(testing.allocator, "library_function", 0x1000, 0x20);
    const libs = try testing.allocator.alloc(Library, 1);
    libs[0] = .{
        .name = try testing.allocator.dupe(u8, "libdemo"),
        .path = try testing.allocator.dupe(u8, "/relocated/libdemo.so.1"),
        .symbols = symbols,
    };
    try project.restoreAddressRename(0x2000, "main_global", null);
    try project.restoreAddressRename(0x2000, "library_global", "libdemo.so.1");
    try project.restoreVariableRename(0x1000, "x", "main_local", null);
    try project.restoreVariableRename(0x1000, "x", "library_local", "libdemo.so.1");
    project.adopt(app, libs);
    try testing.expectEqualStrings("main_function", project.displayForAddress(0x1000, null).?);
    try testing.expectEqualStrings("library_function", project.displayForAddress(0x1000, 0).?);
    try testing.expectEqualStrings("main_global", project.displayForAddress(0x2000, null).?);
    try testing.expectEqualStrings("library_global", project.displayForAddress(0x2000, 0).?);
    try testing.expectEqualStrings("main_local", project.variableName(0x1000, "x", null).?);
    try testing.expectEqualStrings("library_local", project.variableName(0x1000, "x", 0).?);
    try project.putVariableRename(0x1000, "x", "edited_library", 0);
    try project.putAddressRename(0x2000, "edited_global", 0);
    try testing.expectEqualStrings("main_local", project.variableName(0x1000, "x", null).?);
    try testing.expectEqualStrings("edited_library", project.variableName(0x1000, "x", 0).?);
    try testing.expectEqualStrings("main_global", project.displayForAddress(0x2000, null).?);
    try testing.expectEqualStrings("edited_global", project.displayForAddress(0x2000, 0).?);
}

test "word marks are scoped per function and image and take the next free color" {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();
    try testing.expectEqual(@as(?u8, 0), try project.toggleHighlight(0x1000, "value", null));
    try testing.expectEqual(@as(?u8, 1), try project.toggleHighlight(0x1000, "count", null));
    // Same word in another function or image is a different mark.
    try testing.expectEqual(@as(?u8, null), project.highlightColor(0x2000, "value", null));
    try project.restoreHighlight(0x1000, "value", 4, "libdemo.so.1");
    try testing.expectEqual(@as(?u8, 0), project.highlightColor(0x1000, "value", null));
    // Removing frees its slot for the next mark in that function.
    try testing.expectEqual(@as(?u8, null), try project.toggleHighlight(0x1000, "value", null));
    try testing.expectEqual(@as(?u8, null), project.highlightColor(0x1000, "value", null));
    try testing.expectEqual(@as(?u8, 0), try project.toggleHighlight(0x1000, "rax", null));
    try testing.expectError(error.InvalidHighlight, project.restoreHighlight(0x1000, "x", highlight_colors, null));
}

test "malformed high addresses cannot overflow symbol or section lookups" {
    var project = try Project.init(testing.allocator, "/tmp/demo");
    defer project.deinit();
    const app = try testing.allocator.alloc(Symbol, 1);
    app[0] = try testSymbol(testing.allocator, "high", std.math.maxInt(u64) - 1, 0x20);
    project.adopt(app, &.{});
    try testing.expectEqualStrings("high", project.findSymbol("ffffffffffffffff").?.raw_name);
    const sections = [_]Section{.{ .address = std.math.maxInt(u64), .offset = 0, .size = 10, .alloc = true }};
    const strings = try parseStrings(testing.allocator, " 1 overflow\n", &sections);
    defer testing.allocator.free(strings);
    try testing.expectEqual(@as(usize, 0), strings.len);
}
