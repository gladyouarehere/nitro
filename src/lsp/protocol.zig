//! protocol — LSP wire types and JSON (de)serialization for the subset nitro uses.
//!
//! Outgoing messages: `encodeRequest`/`encodeNotification` render JSON-RPC 2.0
//! envelopes; the caller frames them with `jsonrpc.encodeFrame`. Incoming
//! messages: the `parse*` family converts a `std.json.Value` into owned,
//! plain-data structs. Every parsed struct owns its strings and frees them
//! exactly once via its `deinit` — the LSP client hands parsed payloads
//! across an SPSC ring, so ownership must be explicit end to end.
//!
//! Parsing is defensive: missing optional fields become null, missing
//! required fields cause `error.InvalidLsp` (the caller drops the message),
//! and server-side null results are represented by the payload where the
//! protocol permits them (for example, no definition at a position).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Position = @import("position.zig").Position;

pub const Range = struct {
    start: Position = .{},
    end: Position = .{},
};

/// `TextDocumentSyncKind` from the server's `textDocumentSync` capability:
/// how the client must deliver `textDocument/didChange`. The client's own
/// historical behavior is `.full` (the whole document per notification),
/// which is also the default whenever the capability is absent or
/// malformed.
pub const SyncKind = enum(i64) {
    none = 0,
    full = 1,
    incremental = 2,
};

/// One `contentChanges` entry the caller hands to the client (and the
/// client renders on the wire): `range` selects the text to replace,
/// positions counting UTF-16 code units per line like every LSP position.
/// Without a `range` the entry replaces the whole document.
pub const ContentChange = struct {
    range: ?Range = null,
    text: []const u8,
};

/// One published diagnostic. Owns `code`, `source` and `message`.
pub const Diagnostic = struct {
    range: Range = .{},
    severity: ?u8 = null, // 1=Error 2=Warning 3=Information 4=Hint
    code: ?[]u8 = null,
    source: ?[]u8 = null,
    message: []u8,

    pub fn deinit(self: *Diagnostic, gpa: Allocator) void {
        if (self.code) |c| gpa.free(c);
        if (self.source) |s| gpa.free(s);
        gpa.free(self.message);
        self.* = undefined;
    }
};

/// One `textDocument/publishDiagnostics` notification. Owns everything.
pub const Diagnostics = struct {
    uri: []u8,
    version: ?i64,
    items: []Diagnostic,

    pub fn deinit(self: *Diagnostics, gpa: Allocator) void {
        gpa.free(self.uri);
        for (self.items) |*item| item.deinit(gpa);
        gpa.free(self.items);
        self.* = undefined;
    }
};

/// A hover result with rendered plaintext contents. Owns `contents`.
pub const Hover = struct {
    contents: []u8,
    range: ?Range = null,

    pub fn deinit(self: *Hover, gpa: Allocator) void {
        gpa.free(self.contents);
        self.* = undefined;
    }
};

/// One completion entry. Owns all present strings.
pub const CompletionItem = struct {
    label: []u8,
    kind: ?u8 = null,
    detail: ?[]u8 = null,
    insert_text: ?[]u8 = null, // insertText; callers fall back to label
    filter_text: ?[]u8 = null,
    sort_text: ?[]u8 = null,
    /// Original server order, retained as the final context-aware tie-break.
    server_rank: u32 = 0,
    text_edit: ?CompletionTextEdit = null,

    pub fn deinit(self: *CompletionItem, gpa: Allocator) void {
        gpa.free(self.label);
        if (self.detail) |d| gpa.free(d);
        if (self.insert_text) |t| gpa.free(t);
        if (self.filter_text) |t| gpa.free(t);
        if (self.sort_text) |t| gpa.free(t);
        if (self.text_edit) |*edit| edit.deinit(gpa);
        self.* = undefined;
    }
};

/// The useful subset of CompletionItem.textEdit. InsertReplaceEdit is
/// normalized to its `replace` range, which is the range Tab must replace.
pub const CompletionTextEdit = struct {
    range: Range,
    new_text: []u8,
    is_insert_replace: bool = false,

    pub fn deinit(self: *CompletionTextEdit, gpa: Allocator) void {
        gpa.free(self.new_text);
        self.* = undefined;
    }
};
/// One entry of textDocument/documentSymbol, flattened in document order.
/// Owns `name` and `container` (the enclosing symbol's name, or empty).
pub const Symbol = struct {
    name: []u8,
    container: []u8,
    /// LSP SymbolKind (1..26); 0 when the server sent something else.
    kind: u8,
    /// Where to jump: the name itself (selectionRange) when available.
    position: Position,
    /// Nesting depth in a hierarchical response; 0 for flat ones.
    depth: u8,

    pub fn deinit(self: *Symbol, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.container);
        self.* = undefined;
    }

    /// Short lowercase label for an LSP SymbolKind.
    pub fn kindName(kind: u8) []const u8 {
        const names = [_][]const u8{
            "symbol",    "file",     "module",   "namespace", "package",  "class",       "method",
            "property",  "field",    "ctor",     "enum",      "iface",    "function",    "variable",
            "constant",  "string",   "number",   "boolean",   "array",    "object",      "key",
            "null",      "member",   "struct",   "event",     "operator", "type param",
        };
        return if (kind < names.len) names[kind] else "symbol";
    }
};

/// A definition target in a source document. Owns `uri`.
pub const Location = struct {
    uri: []u8,
    range: Range,

    pub fn deinit(self: *Location, gpa: Allocator) void {
        gpa.free(self.uri);
        self.* = undefined;
    }
};

/// A definition target with a distinct selection range. Owns `target_uri`.
pub const LocationLink = struct {
    origin_selection_range: ?Range = null,
    target_uri: []u8,
    target_range: Range,
    target_selection_range: Range,

    pub fn deinit(self: *LocationLink, gpa: Allocator) void {
        gpa.free(self.target_uri);
        self.* = undefined;
    }
};

/// The three shapes accepted by `textDocument/definition`: no result, one
/// or more Locations, or one or more LocationLinks. A null result is a valid
/// empty result (not a parse failure).
pub const Definition = union(enum) {
    none,
    locations: []Location,
    links: []LocationLink,

    pub fn deinit(self: *Definition, gpa: Allocator) void {
        switch (self.*) {
            .none => {},
            .locations => |items| {
                for (items) |*item| item.deinit(gpa);
                gpa.free(items);
            },
            .links => |items| {
                for (items) |*item| item.deinit(gpa);
                gpa.free(items);
            },
        }
        self.* = undefined;
    }
};

/// Request kinds the client tracks (used for response correlation).
pub const Kind = enum { initialize, hover, completion, definition, references, symbols };

pub const FailureReason = enum {
    timeout, // our deadline expired before the response arrived
    cancelled, // server answered with RequestCancelled
    server_error, // server answered with a JSON-RPC error object
    no_document, // request issued before any document was open
    overloaded, // worker pending table full; request never sent
};

/// A failed or abandoned request. Owns `message`.
pub const Failure = struct {
    id: i64,
    kind: Kind,
    doc_version: i64, // document version at request time (staleness tag)
    reason: FailureReason,
    message: []const u8,

    pub fn deinit(self: *Failure, gpa: Allocator) void {
        gpa.free(self.message);
        self.* = undefined;
    }
};

/// A successful response payload. Owns everything it contains.
pub const Payload = union(enum) {
    /// Raw JSON of the initialize result (capabilities etc.).
    initialize: []u8,
    hover: ?Hover, // null = well-formed response, server has no hover
    completion: []CompletionItem,
    definition: Definition,
    references: []Location,
    symbols: []Symbol,

    pub fn deinit(self: *Payload, gpa: Allocator) void {
        switch (self.*) {
            .initialize => |raw| gpa.free(raw),
            .hover => |*maybe| {
                if (maybe.*) |*h| h.deinit(gpa);
            },
            .completion => |items| {
                for (items) |*item| item.deinit(gpa);
                gpa.free(items);
            },
            .definition => |*definition| definition.deinit(gpa),
            .references => |items| {
                for (items) |*item| item.deinit(gpa);
                gpa.free(items);
            },
            .symbols => |items| {
                for (items) |*item| item.deinit(gpa);
                gpa.free(items);
            },
        }
        self.* = undefined;
    }
};

pub const Response = struct {
    id: i64,
    kind: Kind,
    doc_version: i64, // document version at request time (staleness tag)
    payload: Payload,

    pub fn deinit(self: *Response, gpa: Allocator) void {
        self.payload.deinit(gpa);
        self.* = undefined;
    }
};

// ---------------------------------------------------------------------------
// Encoding
// ---------------------------------------------------------------------------

/// What this client actually implements. Servers gate features on this:
/// an empty object is why several of them published no diagnostics at all.
pub const client_capabilities = .{
    .general = .{ .positionEncodings = [_][]const u8{"utf-16"} },
    .workspace = .{
        .configuration = true,
        .workspaceFolders = true,
        .didChangeConfiguration = .{ .dynamicRegistration = false },
    },
    .textDocument = .{
        .synchronization = .{
            .dynamicRegistration = false,
            .willSave = false,
            .willSaveWaitUntil = false,
            .didSave = false,
        },
        .publishDiagnostics = .{
            .relatedInformation = false,
            .versionSupport = true,
        },
        .hover = .{
            .dynamicRegistration = false,
            .contentFormat = [_][]const u8{ "plaintext", "markdown" },
        },
        .completion = .{
            .dynamicRegistration = false,
            .contextSupport = false,
            .completionItem = .{
                .snippetSupport = false,
                .insertReplaceSupport = true,
                .documentationFormat = [_][]const u8{"plaintext"},
            },
        },
        .definition = .{
            .dynamicRegistration = false,
        },
        .references = .{
            .dynamicRegistration = false,
        },
        .documentSymbol = .{
            .dynamicRegistration = false,
            .hierarchicalDocumentSymbolSupport = true,
        },
    },
    .window = .{ .workDoneProgress = true },
};

/// Renders a JSON-RPC request envelope (`id` present).
pub fn encodeRequest(gpa: Allocator, id: i64, method: []const u8, params: anytype) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, .{
        .jsonrpc = "2.0",
        .id = id,
        .method = method,
        .params = params,
    }, .{});
}

/// Renders a JSON-RPC notification envelope (no `id` member).
pub fn encodeNotification(gpa: Allocator, method: []const u8, params: anytype) Allocator.Error![]u8 {
    return encodeNotificationWithOptions(gpa, method, params, .{});
}

/// `encodeNotification` with stringify options. didChange needs
/// `emit_null_optional_fields = false`: a change without a range must
/// omit the member, not send `"range": null`.
pub fn encodeNotificationWithOptions(gpa: Allocator, method: []const u8, params: anytype, options: std.json.Stringify.Options) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, .{
        .jsonrpc = "2.0",
        .method = method,
        .params = params,
    }, options);
}

/// Renders a JSON-RPC error response (e.g. -32601 MethodNotFound for
/// server→client requests this client does not implement). Never leave a
/// server request unanswered: the server would wait forever.
pub fn encodeErrorResponse(gpa: Allocator, id: i64, code: i64, message: []const u8) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, .{
        .jsonrpc = "2.0",
        .id = id,
        .@"error" = .{ .code = code, .message = message },
    }, .{});
}

// ---------------------------------------------------------------------------
// Parsing
// ---------------------------------------------------------------------------

pub const ParseError = error{ InvalidLsp, NullResult, OutOfMemory };

fn getInt(value: ?std.json.Value) ?i64 {
    const v = value orelse return null;
    return switch (v) {
        .integer => |i| i,
        else => null,
    };
}

fn dupString(gpa: Allocator, value: ?std.json.Value) Allocator.Error!?[]u8 {
    const v = value orelse return null;
    return switch (v) {
        .string => |s| try gpa.dupe(u8, s),
        else => null,
    };
}

/// Reads the negotiated `textDocumentSync` change kind out of a parsed
/// initialize result. The capability is either a bare `TextDocumentSyncKind`
/// number or a `TextDocumentSyncOptions` object with a `change` member.
/// Absent or malformed → null; the client then keeps its historical
/// full-document sync.
pub fn serverSyncKind(initialize_result: std.json.Value) ?SyncKind {
    if (initialize_result != .object) return null;
    const caps = initialize_result.object.get("capabilities") orelse return null;
    if (caps != .object) return null;
    const sync = caps.object.get("textDocumentSync") orelse return null;
    const raw: ?i64 = switch (sync) {
        .integer => |i| i,
        .object => |o| getInt(o.get("change")),
        else => null,
    };
    const kind = raw orelse return null;
    return switch (kind) {
        0 => .none,
        1 => .full,
        2 => .incremental,
        else => null,
    };
}

fn parsePosition(value: ?std.json.Value) Position {
    const v = value orelse return .{};
    if (v != .object) return .{};
    const line = getInt(v.object.get("line")) orelse 0;
    const character = getInt(v.object.get("character")) orelse 0;
    return .{
        .line = if (line > 0) @intCast(@min(line, std.math.maxInt(u32))) else 0,
        .character = if (character > 0) @intCast(@min(character, std.math.maxInt(u32))) else 0,
    };
}

fn parseRange(value: ?std.json.Value) Range {
    const v = value orelse return .{};
    if (v != .object) return .{};
    return .{
        .start = parsePosition(v.object.get("start")),
        .end = parsePosition(v.object.get("end")),
    };
}

fn requiredString(value: ?std.json.Value) ParseError![]const u8 {
    const v = value orelse return error.InvalidLsp;
    return switch (v) {
        .string => |s| s,
        else => error.InvalidLsp,
    };
}

fn requiredRange(value: ?std.json.Value) ParseError!Range {
    const v = value orelse return error.InvalidLsp;
    if (v != .object) return error.InvalidLsp;
    if (v.object.get("start") == null or v.object.get("end") == null) return error.InvalidLsp;
    if (v.object.get("start").? != .object or v.object.get("end").? != .object) return error.InvalidLsp;
    return parseRange(v);
}

fn parseLocation(gpa: Allocator, value: std.json.Value) ParseError!Location {
    if (value != .object) return error.InvalidLsp;
    const uri = try gpa.dupe(u8, try requiredString(value.object.get("uri")));
    errdefer gpa.free(uri);
    return .{
        .uri = uri,
        .range = try requiredRange(value.object.get("range")),
    };
}

fn parseLocationLink(gpa: Allocator, value: std.json.Value) ParseError!LocationLink {
    if (value != .object) return error.InvalidLsp;
    const target_uri = try gpa.dupe(u8, try requiredString(value.object.get("targetUri")));
    errdefer gpa.free(target_uri);
    return .{
        .origin_selection_range = if (value.object.get("originSelectionRange")) |range|
            if (range == .object) parseRange(range) else null
        else
            null,
        .target_uri = target_uri,
        .target_range = try requiredRange(value.object.get("targetRange")),
        .target_selection_range = try requiredRange(value.object.get("targetSelectionRange")),
    };
}

/// Parses the result of `textDocument/definition`, preserving whether the
/// server returned Locations or LocationLinks. A null result is an owned,
/// valid empty result.
pub fn parseDefinition(gpa: Allocator, result: std.json.Value) ParseError!Definition {
    if (result == .null) return .none;
    if (result == .object) {
        if (result.object.get("targetUri") != null) {
            var links = try gpa.alloc(LocationLink, 1);
            errdefer gpa.free(links);
            links[0] = try parseLocationLink(gpa, result);
            return .{ .links = links };
        }
        var locations = try gpa.alloc(Location, 1);
        errdefer gpa.free(locations);
        locations[0] = try parseLocation(gpa, result);
        return .{ .locations = locations };
    }
    if (result != .array) return error.InvalidLsp;
    if (result.array.items.len == 0) {
        const locations = try gpa.alloc(Location, 0);
        return .{ .locations = locations };
    }
    const first = result.array.items[0];
    if (first != .object) return error.InvalidLsp;
    if (first.object.get("targetUri") != null) {
        var links = try gpa.alloc(LocationLink, result.array.items.len);
        var initialized: usize = 0;
        errdefer {
            for (links[0..initialized]) |*link| link.deinit(gpa);
            gpa.free(links);
        }
        for (result.array.items) |entry| {
            links[initialized] = try parseLocationLink(gpa, entry);
            initialized += 1;
        }
        return .{ .links = links };
    }
    var locations = try gpa.alloc(Location, result.array.items.len);
    var initialized: usize = 0;
    errdefer {
        for (locations[0..initialized]) |*location| location.deinit(gpa);
        gpa.free(locations);
    }
    for (result.array.items) |entry| {
        locations[initialized] = try parseLocation(gpa, entry);
        initialized += 1;
    }
    return .{ .locations = locations };
}

/// Parses a `textDocument/publishDiagnostics` params object.
pub fn parseDiagnostics(gpa: Allocator, params: std.json.Value) ParseError!Diagnostics {
    if (params != .object) return error.InvalidLsp;
    const obj = params.object;
    const uri = obj.get("uri") orelse return error.InvalidLsp;
    if (uri != .string) return error.InvalidLsp;
    var items: std.ArrayList(Diagnostic) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(gpa);
        items.deinit(gpa);
    }
    if (obj.get("diagnostics")) |diags| {
        if (diags == .array) {
            for (diags.array.items) |entry| {
                if (entry != .object) continue;
                const d = entry.object;
                const message = (try dupString(gpa, d.get("message"))) orelse continue;
                var diag = Diagnostic{
                    .range = parseRange(d.get("range")),
                    .severity = null,
                    .code = null,
                    .source = null,
                    .message = message,
                };
                errdefer diag.deinit(gpa);
                diag.severity = blk: {
                    const raw = getInt(d.get("severity")) orelse break :blk null;
                    if (raw < 1 or raw > 4) break :blk null;
                    break :blk @intCast(raw);
                };
                // Diagnostic.code is number | string; stringify numbers.
                if (d.get("code")) |code| switch (code) {
                    .string => |s| diag.code = try gpa.dupe(u8, s),
                    .integer => |i| diag.code = try std.fmt.allocPrint(gpa, "{d}", .{i}),
                    else => {},
                };
                diag.source = try dupString(gpa, d.get("source"));
                try items.append(gpa, diag);
            }
        }
    }
    const owned_uri = try gpa.dupe(u8, uri.string);
    errdefer gpa.free(owned_uri);
    return .{
        .uri = owned_uri,
        .version = getInt(obj.get("version")),
        .items = try items.toOwnedSlice(gpa),
    };
}

/// Parses a hover result. Contents are rendered to plaintext: a bare string
/// is used as-is, a MarkupContent/object contributes its "value", and an
/// array joins the values of its entries with blank lines.
pub fn parseHover(gpa: Allocator, result: std.json.Value) ParseError!Hover {
    if (result == .null) return error.NullResult;
    var contents: std.ArrayList(u8) = .empty;
    errdefer contents.deinit(gpa);

    // The result is either the contents payload itself (bare string or
    // array) or an object `{contents: string|MarkupContent|[], range?: ...}`.
    const payload: ?std.json.Value = switch (result) {
        .object => |obj| blk: {
            if (obj.get("contents")) |c| break :blk c;
            if (obj.get("value")) |v| break :blk v;
            break :blk null;
        },
        else => result,
    };
    switch (payload orelse .null) {
        .string => |s| try contents.appendSlice(gpa, s),
        .object => |obj| {
            if (obj.get("value")) |v| {
                if (v == .string) try contents.appendSlice(gpa, v.string);
            }
        },
        .array => |entries| {
            for (entries.items, 0..) |entry, i| {
                const piece: ?[]const u8 = switch (entry) {
                    .string => |s| s,
                    .object => |o| if (o.get("value")) |v| (if (v == .string) v.string else null) else null,
                    else => null,
                };
                if (piece) |p| {
                    if (i != 0) try contents.appendSlice(gpa, "\n\n");
                    try contents.appendSlice(gpa, p);
                }
            }
        },
        else => {},
    }
    var hover = Hover{
        .contents = try contents.toOwnedSlice(gpa),
        .range = null,
    };
    if (result == .object) {
        if (result.object.get("range")) |range| {
            if (range == .object) hover.range = parseRange(range);
        }
    }
    return hover;
}

/// Parses a completion result: an array of items or `{ items: [...] }`.
pub fn parseCompletionItems(gpa: Allocator, result: std.json.Value) ParseError![]CompletionItem {
    if (result == .null) return error.NullResult;
    const list: std.json.Array = switch (result) {
        .array => |a| a,
        .object => |obj| switch (obj.get("items") orelse return error.InvalidLsp) {
            .array => |a| a,
            else => return error.InvalidLsp,
        },
        else => return error.InvalidLsp,
    };

    var items: std.ArrayList(CompletionItem) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(gpa);
        items.deinit(gpa);
    }
    for (list.items) |entry| {
        if (entry != .object) continue;
        const o = entry.object;
        const label = (try dupString(gpa, o.get("label"))) orelse continue; // required
        var item = CompletionItem{ .label = label, .server_rank = @intCast(items.items.len) };
        errdefer item.deinit(gpa);
        item.kind = blk: {
            const raw = getInt(o.get("kind")) orelse break :blk null;
            if (raw < 1 or raw > 25) break :blk null;
            break :blk @intCast(raw);
        };
        item.detail = try dupString(gpa, o.get("detail"));
        item.insert_text = try dupString(gpa, o.get("insertText"));
        item.filter_text = try dupString(gpa, o.get("filterText"));
        item.sort_text = try dupString(gpa, o.get("sortText"));
        if (o.get("textEdit")) |raw_edit| {
            if (raw_edit == .object) {
                const edit = raw_edit.object;
                const range_value = edit.get("replace") orelse edit.get("range");
                const new_text = edit.get("newText");
                if (range_value != null and new_text != null and new_text.? == .string) {
                    const range = try requiredRange(range_value);
                    const replacement_text = try gpa.dupe(u8, new_text.?.string);
                    item.text_edit = .{
                        .range = range,
                        .new_text = replacement_text,
                        .is_insert_replace = edit.get("replace") != null,
                    };
                }
            }
        }
        try items.append(gpa, item);
    }
    return items.toOwnedSlice(gpa);
}

/// Parses textDocument/references. The protocol permits null as an empty
/// result; every returned URI remains owned by the response.
pub fn parseReferences(gpa: Allocator, result: std.json.Value) ParseError![]Location {
    if (result == .null) return gpa.alloc(Location, 0);
    if (result != .array) return error.InvalidLsp;
    var locations = try gpa.alloc(Location, result.array.items.len);
    var initialized: usize = 0;
    errdefer {
        for (locations[0..initialized]) |*location| location.deinit(gpa);
        gpa.free(locations);
    }
    for (result.array.items) |entry| {
        locations[initialized] = try parseLocation(gpa, entry);
        initialized += 1;
    }
    return locations;
}
/// Parses textDocument/documentSymbol: either hierarchical DocumentSymbol[]
/// (flattened depth-first, children after their parent) or flat
/// SymbolInformation[]. Null is an empty result. Entries without a name
/// are skipped; nesting deeper than 32 levels is not followed.
pub fn parseSymbols(gpa: Allocator, result: std.json.Value) ParseError![]Symbol {
    var symbols: std.ArrayList(Symbol) = .empty;
    errdefer {
        for (symbols.items) |*symbol| symbol.deinit(gpa);
        symbols.deinit(gpa);
    }
    switch (result) {
        .null => {},
        .array => |entries| try appendSymbols(gpa, &symbols, entries.items, "", 0),
        else => return error.InvalidLsp,
    }
    return symbols.toOwnedSlice(gpa);
}

fn appendSymbols(gpa: Allocator, out: *std.ArrayList(Symbol), entries: []const std.json.Value, parent: []const u8, depth: u8) ParseError!void {
    for (entries) |entry| {
        if (entry != .object) continue;
        const object = entry.object;
        const name_value = object.get("name") orelse continue;
        if (name_value != .string) continue;
        const raw_kind = getInt(object.get("kind")) orelse 0;
        // DocumentSymbol carries ranges directly; SymbolInformation carries a
        // location and an optional containerName.
        const location = object.get("location");
        const position = if (object.get("selectionRange")) |range|
            parseRange(range).start
        else if (object.get("range")) |range|
            parseRange(range).start
        else if (location != null and location.? == .object)
            parseRange(location.?.object.get("range")).start
        else
            continue;
        const container_text: []const u8 = if (object.get("containerName")) |value|
            (if (value == .string) value.string else parent)
        else
            parent;
        const name = try gpa.dupe(u8, name_value.string);
        errdefer gpa.free(name);
        const container = try gpa.dupe(u8, container_text);
        errdefer gpa.free(container);
        try out.append(gpa, .{
            .name = name,
            .container = container,
            .kind = if (raw_kind >= 1 and raw_kind <= 26) @intCast(raw_kind) else 0,
            .position = position,
            .depth = depth,
        });
        if (depth < 32) if (object.get("children")) |children| if (children == .array) {
            try appendSymbols(gpa, out, children.array.items, name_value.string, depth + 1);
        };
    }
}

test "document symbols flatten hierarchical and flat responses" {
    const gpa = std.testing.allocator;
    const hierarchical =
        \\[{"name":"Spring","kind":23,"range":{"start":{"line":2,"character":0},"end":{"line":40,"character":1}},
        \\  "selectionRange":{"start":{"line":2,"character":10},"end":{"line":2,"character":16}},
        \\  "children":[{"name":"init","kind":12,"range":{"start":{"line":5,"character":4},"end":{"line":9,"character":5}},
        \\    "selectionRange":{"start":{"line":5,"character":11},"end":{"line":5,"character":15}}}]},
        \\ {"kind":12},
        \\ {"name":"main","kind":12,"range":{"start":{"line":50,"character":0},"end":{"line":52,"character":1}}}]
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, hierarchical, .{});
    defer parsed.deinit();
    const symbols = try parseSymbols(gpa, parsed.value);
    defer {
        for (symbols) |*symbol| symbol.deinit(gpa);
        gpa.free(symbols);
    }
    try std.testing.expectEqual(@as(usize, 3), symbols.len);
    try std.testing.expectEqualStrings("Spring", symbols[0].name);
    try std.testing.expectEqual(Position{ .line = 2, .character = 10 }, symbols[0].position);
    try std.testing.expectEqualStrings("init", symbols[1].name);
    try std.testing.expectEqualStrings("Spring", symbols[1].container);
    try std.testing.expectEqual(@as(u8, 1), symbols[1].depth);
    try std.testing.expectEqualStrings("function", Symbol.kindName(symbols[1].kind));
    try std.testing.expectEqualStrings("main", symbols[2].name);
    try std.testing.expectEqual(@as(u32, 50), symbols[2].position.line);

    const flat =
        \\[{"name":"helper","kind":12,"containerName":"util",
        \\  "location":{"uri":"file:///a.py","range":{"start":{"line":7,"character":4},"end":{"line":7,"character":10}}}}]
    ;
    var parsed_flat = try std.json.parseFromSlice(std.json.Value, gpa, flat, .{});
    defer parsed_flat.deinit();
    const flat_symbols = try parseSymbols(gpa, parsed_flat.value);
    defer {
        for (flat_symbols) |*symbol| symbol.deinit(gpa);
        gpa.free(flat_symbols);
    }
    try std.testing.expectEqual(@as(usize, 1), flat_symbols.len);
    try std.testing.expectEqualStrings("util", flat_symbols[0].container);
    try std.testing.expectEqual(Position{ .line = 7, .character = 4 }, flat_symbols[0].position);

    const none = try parseSymbols(gpa, .null);
    gpa.free(none);
}

/// Parses a successful response body for `kind`. `result` must be the
/// response object's "result" member.
pub fn parseSuccessResponse(gpa: Allocator, kind: Kind, id: i64, doc_version: i64, result: std.json.Value) ParseError!Response {
    const payload: Payload = switch (kind) {
        .initialize => .{ .initialize = try stringifyValue(gpa, result) },
        .hover => .{ .hover = switch (result) {
            .null => null,
            else => try parseHover(gpa, result),
        } },
        .completion => .{ .completion = try parseCompletionItems(gpa, result) },
        .definition => .{ .definition = try parseDefinition(gpa, result) },
        .references => .{ .references = try parseReferences(gpa, result) },
        .symbols => .{ .symbols = try parseSymbols(gpa, result) },
    };
    return .{ .id = id, .kind = kind, .doc_version = doc_version, .payload = payload };
}

/// Parses a JSON-RPC error object into a Failure.
pub fn parseFailure(gpa: Allocator, kind: Kind, id: i64, doc_version: i64, err_obj: std.json.Value) ParseError!Failure {
    if (err_obj != .object) return error.InvalidLsp;
    const code = getInt(err_obj.object.get("code")) orelse return error.InvalidLsp;
    const reason: FailureReason = switch (code) {
        -32800 => .cancelled, // RequestCancelled
        else => .server_error,
    };
    var message: []u8 = try gpa.dupe(u8, "server error");
    errdefer gpa.free(message);
    if (err_obj.object.get("message")) |m| {
        if (m == .string) {
            gpa.free(message);
            message = try gpa.dupe(u8, m.string);
        }
    }
    return .{ .id = id, .kind = kind, .doc_version = doc_version, .reason = reason, .message = message };
}

/// Re-renders a parsed JSON value (used to pass opaque results through).
fn stringifyValue(gpa: Allocator, value: std.json.Value) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, value, .{});
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn parse(gpa: Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, gpa, text, .{ .max_value_len = 1 << 24 });
}

test "encodeRequest/encodeNotification produce valid JSON-RPC envelopes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = try encodeRequest(a, 7, "textDocument/hover", .{
        .textDocument = .{ .uri = "file:///a b.zig" },
        .position = .{ .line = 3, .character = 12 },
    });
    const parsed = try parse(a, req);
    try testing.expectEqual(@as(i64, 7), parsed.object.get("id").?.integer);
    try testing.expectEqualStrings("textDocument/hover", parsed.object.get("method").?.string);
    try testing.expectEqual(@as(i64, 3), parsed.object.get("params").?.object.get("position").?.object.get("line").?.integer);
    // String values are escaped, not spliced.
    try testing.expectEqualStrings("file:///a b.zig", parsed.object.get("params").?.object.get("textDocument").?.object.get("uri").?.string);

    const note = try encodeNotification(a, "initialized", std.json.Value{ .object = .empty });
    const parsed_note = try parse(a, note);
    try testing.expect(parsed_note.object.get("id") == null);
    try testing.expectEqualStrings("2.0", parsed_note.object.get("jsonrpc").?.string);
    try testing.expect(parsed_note.object.get("params").? == .object);
}

test "parseDiagnostics: full object with uri, version, severities, numeric code" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const params = try parse(arena.allocator(),
        \\{"uri":"file:///t.zig","version":3,"diagnostics":[
        \\ {"range":{"start":{"line":1,"character":2},"end":{"line":1,"character":5}},
        \\  "severity":2,"code":42,"source":"zls","message":"unused variable"},
        \\ {"message":"unterminated string"},
        \\ {"severity":9,"range":5,"message":"weird"}]}
    );
    var diags = try parseDiagnostics(testing.allocator, params);
    defer diags.deinit(testing.allocator);

    try testing.expectEqualStrings("file:///t.zig", diags.uri);
    try testing.expectEqual(@as(?i64, 3), diags.version);
    try testing.expectEqual(@as(usize, 3), diags.items.len);
    try testing.expectEqual(@as(u32, 1), diags.items[0].range.start.line);
    try testing.expectEqual(@as(u32, 2), diags.items[0].range.start.character);
    try testing.expectEqual(@as(?u8, 2), diags.items[0].severity);
    try testing.expectEqualStrings("42", diags.items[0].code.?);
    try testing.expectEqualStrings("zls", diags.items[0].source.?);
    try testing.expectEqualStrings("unused variable", diags.items[0].message);
    try testing.expect(diags.items[1].severity == null);
    // severity out of range and non-object range are dropped, not fatal.
    try testing.expect(diags.items[2].severity == null);
    try testing.expectEqual(@as(u32, 0), diags.items[2].range.start.line);
}

test "parseDiagnostics: missing uri is InvalidLsp" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const params = try parse(arena.allocator(), "{\"diagnostics\":[]}");
    try testing.expectError(error.InvalidLsp, parseDiagnostics(testing.allocator, params));
}

test "parseHover: string, markup object, array, and null result" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var hover = try parseHover(testing.allocator, try parse(a, "\"plain hover\""));
    defer hover.deinit(testing.allocator);
    try testing.expectEqualStrings("plain hover", hover.contents);

    var markup = try parseHover(testing.allocator, try parse(a,
        \\{"contents":{"kind":"markdown","value":"**bold**"},"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":3}}}
    ));
    defer markup.deinit(testing.allocator);
    try testing.expectEqualStrings("**bold**", markup.contents);
    try testing.expect(markup.range != null);

    var joined = try parseHover(testing.allocator, try parse(a,
        \\[{"value":"first"},{"value":"second"},"third"]
    ));
    defer joined.deinit(testing.allocator);
    try testing.expectEqualStrings("first\n\nsecond\n\nthird", joined.contents);

    try testing.expectError(error.NullResult, parseHover(testing.allocator, .null));
}

test "parseCompletionItems: bare array, wrapped object, item fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const items = try parseCompletionItems(testing.allocator, try parse(a,
        \\[{"label":"foo","kind":3,"detail":"fn foo()","insertText":"foo","filterText":"f-o-o","sortText":"001","textEdit":{"range":{"start":{"line":1,"character":2},"end":{"line":1,"character":5}},"newText":"foobar"}},
        \\ {"label":"bar","kind":99},
        \\ {"kind":2,"detail":"no label"}]
    ));
    defer {
        for (items) |*item| item.deinit(testing.allocator);
        testing.allocator.free(items);
    }
    try testing.expectEqual(@as(usize, 2), items.len); // label-less entry skipped
    try testing.expectEqualStrings("foo", items[0].label);
    try testing.expectEqual(@as(?u8, 3), items[0].kind);
    try testing.expectEqualStrings("fn foo()", items[0].detail.?);
    try testing.expectEqualStrings("foo", items[0].insert_text.?);
    try testing.expectEqualStrings("f-o-o", items[0].filter_text.?);
    try testing.expectEqualStrings("001", items[0].sort_text.?);
    try testing.expectEqual(@as(u32, 0), items[0].server_rank);
    try testing.expectEqualStrings("foobar", items[0].text_edit.?.new_text);
    try testing.expectEqual(@as(u32, 1), items[0].text_edit.?.range.start.line);
    try testing.expectEqual(@as(u32, 5), items[0].text_edit.?.range.end.character);
    try testing.expect(items[1].kind == null); // kind out of range dropped

    const wrapped = try parseCompletionItems(testing.allocator, try parse(a, "{\"items\":[{\"label\":\"x\"}]}"));
    defer {
        for (wrapped) |*item| item.deinit(testing.allocator);
        testing.allocator.free(wrapped);
    }
    try testing.expectEqual(@as(usize, 1), wrapped.len);
}

test "completion insert-replace preserves the explicit replacement boundary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const items = try parseCompletionItems(testing.allocator, try parse(arena.allocator(),
        \\[{"label":"import","textEdit":{"insert":{"start":{"line":0,"character":1},"end":{"line":0,"character":3}},"replace":{"start":{"line":0,"character":1},"end":{"line":0,"character":7}},"newText":"import"}},
        \\ {"label":"ordinary","textEdit":{"range":{"start":{"line":2,"character":0},"end":{"line":4,"character":2}},"newText":"explicit"}}]
    ));
    defer {
        for (items) |*item| item.deinit(testing.allocator);
        testing.allocator.free(items);
    }
    try testing.expect(items[0].text_edit.?.is_insert_replace);
    try testing.expectEqual(@as(u32, 1), items[0].text_edit.?.range.start.character);
    try testing.expectEqual(@as(u32, 7), items[0].text_edit.?.range.end.character);
    try testing.expect(!items[1].text_edit.?.is_insert_replace);
    try testing.expectEqual(@as(u32, 2), items[1].text_edit.?.range.start.line);
    try testing.expectEqual(@as(u32, 4), items[1].text_edit.?.range.end.line);
}

fn diagnosticOwnershipAllocationFailures(gpa: Allocator, params: std.json.Value) !void {
    var diagnostics = try parseDiagnostics(gpa, params);
    defer diagnostics.deinit(gpa);
    try testing.expectEqualStrings("owned diagnostic", diagnostics.items[0].message);
}

fn completionOwnershipAllocationFailures(gpa: Allocator, params: std.json.Value) !void {
    const items = try parseCompletionItems(gpa, params);
    defer {
        for (items) |*item| item.deinit(gpa);
        gpa.free(items);
    }
    try testing.expect(items[0].text_edit.?.is_insert_replace);
}

test "diagnostic and completion ownership survives every allocation failure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const diagnostics = try parse(arena.allocator(),
        \\{"uri":"file:///owned.zig","version":1,"diagnostics":[{"message":"owned diagnostic","code":42,"source":"zls"},{"message":"second","code":"E1","source":"other"}]}
    );
    try testing.checkAllAllocationFailures(testing.allocator, diagnosticOwnershipAllocationFailures, .{diagnostics});
    const completions = try parse(arena.allocator(),
        \\[{"label":"owned","detail":"detail","insertText":"insert","filterText":"filter","sortText":"001","textEdit":{"insert":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"replace":{"start":{"line":0,"character":0},"end":{"line":0,"character":2}},"newText":"replacement"}},{"label":"second","detail":"detail"}]
    );
    try testing.checkAllAllocationFailures(testing.allocator, completionOwnershipAllocationFailures, .{completions});
}

test "parseReferences owns locations and accepts null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const locations = try parseReferences(testing.allocator, try parse(a,
        \\[{"uri":"file:///one.py","range":{"start":{"line":3,"character":4},"end":{"line":3,"character":8}}},
        \\ {"uri":"file:///two.py","range":{"start":{"line":9,"character":1},"end":{"line":9,"character":5}}}]
    ));
    defer {
        for (locations) |*location| location.deinit(testing.allocator);
        testing.allocator.free(locations);
    }
    try testing.expectEqual(@as(usize, 2), locations.len);
    try testing.expectEqualStrings("file:///two.py", locations[1].uri);
    try testing.expectEqual(@as(u32, 9), locations[1].range.start.line);

    const empty = try parseReferences(testing.allocator, .null);
    defer testing.allocator.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
}

test "parseSuccessResponse and parseFailure round trip through client structs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var response = try parseSuccessResponse(testing.allocator, .hover, 11, 4, try parse(a, "{\"contents\":\"hover text\"}"));
    defer response.deinit(testing.allocator);
    try testing.expectEqual(@as(i64, 11), response.id);
    try testing.expectEqual(@as(i64, 4), response.doc_version);
    try testing.expectEqualStrings("hover text", response.payload.hover.?.contents);

    var init_response = try parseSuccessResponse(testing.allocator, .initialize, 1, 0, try parse(a, "{\"capabilities\":{}}"));
    defer init_response.deinit(testing.allocator);
    _ = try std.json.parseFromSliceLeaky(std.json.Value, a, init_response.payload.initialize, .{}); // parses back

    var failure = try parseFailure(testing.allocator, .completion, 12, 4, try parse(a, "{\"code\":-32800,\"message\":\"cancelled by client\"}"));
    defer failure.deinit(testing.allocator);
    try testing.expectEqual(FailureReason.cancelled, failure.reason);
    try testing.expectEqualStrings("cancelled by client", failure.message);
}

test "parseDefinition owns Location and LocationLink results" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var location = try parseDefinition(testing.allocator, try parse(a,
        \\{"uri":"file:///target.zig","range":{"start":{"line":2,"character":4},"end":{"line":2,"character":9}}}
    ));
    defer location.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), location.locations.len);
    try testing.expectEqualStrings("file:///target.zig", location.locations[0].uri);
    try testing.expectEqual(@as(u32, 2), location.locations[0].range.start.line);
    try testing.expectEqual(@as(u32, 4), location.locations[0].range.start.character);

    var links = try parseDefinition(testing.allocator, try parse(a,
        \\[{"targetUri":"file:///target.zig","targetRange":{"start":{"line":3,"character":0},"end":{"line":3,"character":3}},"targetSelectionRange":{"start":{"line":3,"character":0},"end":{"line":3,"character":1}},"originSelectionRange":{"start":{"line":0,"character":1},"end":{"line":0,"character":2}}}]
    ));
    defer links.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), links.links.len);
    try testing.expectEqualStrings("file:///target.zig", links.links[0].target_uri);
    try testing.expectEqual(@as(u32, 3), links.links[0].target_range.start.line);
    try testing.expectEqual(@as(u32, 1), links.links[0].origin_selection_range.?.start.character);

    var empty = try parseDefinition(testing.allocator, .null);
    defer empty.deinit(testing.allocator);
    try testing.expect(empty == .none);
}
