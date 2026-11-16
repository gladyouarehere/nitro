//! reverse/model — headless symbol, disassembly and jump-history model.
//!
//! The prototype deliberately owns only presentation data: binutils output is
//! parsed here, while process spawning lives in `analysis.zig`. Every parser
//! takes bytes and returns owned values, so tests and the worker share the
//! same path without a filesystem or a window.
const std = @import("std");

pub const max_symbols: usize = 200_000;
pub const default_unknown_size: u64 = 0x400;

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

pub const Target = struct {
    raw_name: []const u8,
    display_name: []const u8,
    address: u64,
    size: u64,
    /// Null for a symbol in the analysed executable/object.
    library_index: ?usize,
};

pub const Project = struct {
    allocator: std.mem.Allocator,
    binary_path: []u8,
    display_name: []u8,
    app_symbols: []Symbol = &.{},
    libraries: []Library = &.{},
    assembly: []AsmLine = &.{},
    assembly_label: []u8 = &.{},
    assembly_address: u64 = 0,
    renames: std.StringHashMap([]u8),

    pub fn init(allocator: std.mem.Allocator, binary_path: []const u8) !Project {
        const path = try allocator.dupe(u8, binary_path);
        errdefer allocator.free(path);
        const name = try allocator.dupe(u8, std.fs.path.basename(binary_path));
        return .{
            .allocator = allocator,
            .binary_path = path,
            .display_name = name,
            .renames = std.StringHashMap([]u8).init(allocator),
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
        self.clearAssembly();
        var it = self.renames.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        self.renames.deinit();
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

    pub fn setAssembly(self: *Project, label: []const u8, address: u64, lines: []AsmLine) !void {
        const allocator = self.allocator;
        self.clearAssembly();
        self.assembly = lines;
        self.assembly_address = address;
        self.assembly_label = try allocator.dupe(u8, label);
    }

    pub fn relabelAssembly(self: *Project, label: []const u8) !void {
        const replacement = try self.allocator.dupe(u8, label);
        self.allocator.free(self.assembly_label);
        self.assembly_label = replacement;
    }

    /// Stores a rename without needing the symbol to be loaded yet. Project
    /// restore uses this before analysis so the parser result is painted with
    /// the saved names the moment it arrives.
    pub fn putRename(self: *Project, raw: []const u8, new_name: []const u8) !void {
        const key = try self.allocator.dupe(u8, raw);
        errdefer self.allocator.free(key);
        const value = try self.allocator.dupe(u8, new_name);
        errdefer self.allocator.free(value);
        if (self.renames.fetchRemove(raw)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }
        try self.renames.put(key, value);
    }

    pub fn clearAssembly(self: *Project) void {
        for (self.assembly) |line| self.allocator.free(line.text);
        self.allocator.free(self.assembly);
        self.allocator.free(self.assembly_label);
        self.assembly = &.{};
        self.assembly_label = &.{};
        self.assembly_address = 0;
    }

    /// Applies every persisted rename to freshly analysed symbols.
    pub fn applyRenames(self: *Project) void {
        for (self.app_symbols) |*symbol| self.refreshDisplay(symbol);
        for (self.libraries) |*library| for (library.symbols) |*symbol| self.refreshDisplay(symbol);
    }

    fn refreshDisplay(self: *Project, symbol: *Symbol) void {
        const desired = self.renames.get(symbol.raw_name) orelse symbol.raw_name;
        if (std.mem.eql(u8, symbol.display_name, desired)) return;
        const replacement = self.allocator.dupe(u8, desired) catch return;
        self.allocator.free(symbol.display_name);
        symbol.display_name = replacement;
    }

    /// Renames by current display name, raw name, or address. The first match
    /// in the analysed binary wins; library symbols are the fallback.
    pub fn rename(self: *Project, query: []const u8, new_name: []const u8) !bool {
        if (new_name.len == 0 or new_name.len > 512) return false;
        const found = self.findSymbol(query) orelse return false;
        const raw = found.raw_name;
        try self.putRename(raw, new_name);
        for (self.app_symbols) |*symbol| {
            if (std.mem.eql(u8, symbol.raw_name, raw)) {
                const replacement = try self.allocator.dupe(u8, new_name);
                self.allocator.free(symbol.display_name);
                symbol.display_name = replacement;
            }
        }
        for (self.libraries) |*library| for (library.symbols) |*symbol| {
            if (std.mem.eql(u8, symbol.raw_name, raw)) {
                const replacement = try self.allocator.dupe(u8, new_name);
                self.allocator.free(symbol.display_name);
                symbol.display_name = replacement;
            }
        };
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

    pub fn assemblyPath(self: *const Project, target: Target) []const u8 {
        if (target.library_index) |index| {
            if (index < self.libraries.len) return self.libraries[index].path;
        }
        return self.binary_path;
    }
};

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
            if (symbol.size != 0 and address >= symbol.address and address < symbol.address + symbol.size)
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
