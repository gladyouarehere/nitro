//! Lua runs only for configuration and explicit editor events. No Lua in drawing.
const std = @import("std");
const Harness = @import("../core/harness.zig").Harness;
const InputEvent = @import("../core/harness.zig").InputEvent;
const commands = @import("commands.zig");
const palette = @import("palette.zig");
pub const c = @import("c_lua");
extern fn nitro_lua_call(state: *c.lua_State, arguments: c_int, results: c_int) c_int;
pub const Language = struct {
    tab_width: u8 = 4,
    name: []const u8,
    extensions: []const []const u8,
    server: []const []const u8,
    grammar: ?[]const u8,
    symbol: ?[:0]const u8,
    query: []const u8,
    query_file: ?[]const u8,
};
pub const Binding = struct {
    keys: []const u8,
    command: []const u8,
    vim_mode: []const u8,
    language: []const u8,
};

test "tab width has global and language defaults independent of tab bytes" {
    var runtime = try Runtime.initWithConfig(std.testing.allocator, false);
    defer runtime.deinit();
    try runtime.evaluate("editor.settings.tab_width = 8; editor.language('custom', {extensions={'.custom'}, tab_width=2})");
    try runtime.catalog();
    try std.testing.expectEqual(@as(u8, 8), runtime.tab_width);
    try std.testing.expectEqual(@as(u8, 8), runtime.language("a.py").?.tab_width);
    try std.testing.expectEqual(@as(u8, 2), runtime.language("a.custom").?.tab_width);
}
pub const Runtime = struct {
    state: *c.lua_State,
    arena: std.heap.ArenaAllocator,
    names: std.ArrayList([]const u8) = .empty,
    languages: std.ArrayList(Language) = .empty,
    bindings: std.ArrayList(Binding) = .empty,
    server_bin: []const u8 = "",
    vim: bool = false,
    /// Whether the caret blinks at all. Off means an untouched editor never
    /// redraws, which is the difference between a settled GPU and one woken
    /// twice a second forever.
    caret_blink: bool = true,
    /// `editor.settings.line_numbers`: gutter default before any M-x toggle.
    line_numbers: bool = false,
    font_size: ?u32 = null,
    font_path: ?[]const u8 = null,
    vim_configured: bool = false,
    tab_width: u8 = 4,
    text_sharpen: ?f32 = null,
    message: [512]u8 = undefined,
    message_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator) !Runtime {
        return initWithConfig(allocator, !@import("builtin").is_test);
    }
    pub fn initWithConfig(allocator: std.mem.Allocator, load_config: bool) !Runtime {
        const state = c.luaL_newstate() orelse return error.OutOfMemory;
        var self: Runtime = .{ .state = state, .arena = std.heap.ArenaAllocator.init(allocator) };
        errdefer self.deinit();
        c.luaL_openlibs(state);
        try self.evaluate(@embedFile("extensions.lua"));
        try self.evaluate(@embedFile("../extensions/c/init.lua"));
        try self.evaluate(@embedFile("../extensions/languages.lua"));
        if (load_config) self.evaluate("editor._load_config()") catch {};
        try self.catalog();
        return self;
    }
    pub fn deinit(self: *Runtime) void {
        c.lua_close(self.state);
        self.arena.deinit();
    }
    pub fn evaluate(self: *Runtime, source: []const u8) !void {
        const l = self.state;
        defer c.lua_settop(l, 0);
        if (c.luaL_loadbufferx(l, source.ptr, source.len, "nitro extension", "t") != c.LUA_OK or
            nitro_lua_call(l, 0, 0) != c.LUA_OK)
        {
            self.report(string(l, -1));
            return error.ExtensionFailed;
        }
    }
    fn report(self: *Runtime, value: []const u8) void {
        self.message_len = @min(value.len, self.message.len);
        @memcpy(self.message[0..self.message_len], value[0..self.message_len]);
        std.debug.print("nitro extension: {s}\n", .{value});
    }
    pub fn notification(self: *Runtime) []const u8 {
        return self.message[0..self.message_len];
    }
    fn copy(self: *Runtime, value: []const u8) ![]const u8 {
        return self.arena.allocator().dupe(u8, value);
    }
    fn field(self: *Runtime, index: c_int, name: [:0]const u8) ![]const u8 {
        _ = c.lua_getfield(self.state, index, name);
        defer c.lua_settop(self.state, -2);
        return self.copy(string(self.state, -1));
    }
    fn strings(self: *Runtime, index: c_int, name: [:0]const u8) ![]const []const u8 {
        const l = self.state;
        _ = c.lua_getfield(l, index, name);
        defer c.lua_settop(l, -2);
        if (c.lua_type(l, -1) != c.LUA_TTABLE) return &.{};
        const result = try self.arena.allocator().alloc([]const u8, c.lua_rawlen(l, -1));
        for (result, 1..) |*item, i| {
            _ = c.lua_rawgeti(l, -1, @intCast(i));
            item.* = try self.copy(string(l, -1));
            c.lua_settop(l, -2);
        }
        return result;
    }
    pub fn catalog(self: *Runtime) !void {
        const l = self.state;
        const a = self.arena.allocator();
        defer c.lua_settop(l, 0);
        self.names.clearRetainingCapacity();
        self.languages.clearRetainingCapacity();
        self.bindings.clearRetainingCapacity();
        _ = c.lua_getglobal(l, "editor");
        self.server_bin = try self.field(-1, "_server_bin");
        _ = c.lua_getfield(l, -1, "settings");
        _ = c.lua_getfield(l, -1, "vim");
        self.vim_configured = c.lua_type(l, -1) == c.LUA_TBOOLEAN;
        self.vim = c.lua_toboolean(l, -1) != 0;
        c.lua_settop(l, -2);
        _ = c.lua_getfield(l, -1, "caret_blink");
        if (c.lua_type(l, -1) != c.LUA_TNIL) self.caret_blink = c.lua_toboolean(l, -1) != 0;
        c.lua_settop(l, -2);
        _ = c.lua_getfield(l, -1, "line_numbers");
        if (c.lua_type(l, -1) != c.LUA_TNIL) self.line_numbers = c.lua_toboolean(l, -1) != 0;
        c.lua_settop(l, -2);
        _ = c.lua_getfield(l, -1, "font_size");
        const size = c.lua_tonumberx(l, -1, null);
        if (std.math.isFinite(size) and size >= 8 and size <= 96) self.font_size = @intFromFloat(size);
        c.lua_settop(l, -2);
        const font_path = try self.field(-1, "font_path");
        self.font_path = if (font_path.len != 0) font_path else null;
        _ = c.lua_getfield(l, -1, "tab_width");
        const tab_width = c.lua_tointegerx(l, -1, null);
        if (tab_width >= 1 and tab_width <= 16) self.tab_width = @intCast(tab_width);
        c.lua_settop(l, -2);
        _ = c.lua_getfield(l, -1, "text_sharpen");
        if (c.lua_type(l, -1) == c.LUA_TNUMBER) {
            const sharpen = c.lua_tonumberx(l, -1, null);
            if (std.math.isFinite(sharpen) and sharpen >= 0 and sharpen <= 1) self.text_sharpen = @floatCast(sharpen);
        }
        c.lua_settop(l, 1);
        _ = c.lua_getfield(l, 1, "_commands");
        c.lua_pushnil(l);
        while (c.lua_next(l, 2) != 0) {
            if (c.lua_type(l, -2) == c.LUA_TSTRING) try self.names.append(a, try self.copy(string(l, -2)));
            c.lua_settop(l, -2);
        }
        c.lua_settop(l, 1);
        _ = c.lua_getfield(l, 1, "_bindings");
        for (1..c.lua_rawlen(l, 2) + 1) |i| {
            _ = c.lua_rawgeti(l, 2, @intCast(i));
            try self.bindings.append(a, .{
                .keys = try self.field(-1, "keys"),
                .command = try self.field(-1, "command"),
                .vim_mode = try self.field(-1, "vim_mode"),
                .language = try self.field(-1, "language"),
            });
            c.lua_settop(l, 2);
        }
        c.lua_settop(l, 1);
        _ = c.lua_getfield(l, 1, "_languages");
        for (1..c.lua_rawlen(l, 2) + 1) |i| {
            _ = c.lua_rawgeti(l, 2, @intCast(i));
            const grammar = try self.field(-1, "grammar");
            const symbol = try self.field(-1, "symbol");
            const query_file = try self.field(-1, "highlights_file");
            _ = c.lua_getfield(l, -1, "tab_width");
            const language_tab_width = c.lua_tointegerx(l, -1, null);
            c.lua_settop(l, -2);
            try self.languages.append(a, .{
                .tab_width = if (language_tab_width >= 1 and language_tab_width <= 16) @intCast(language_tab_width) else self.tab_width,
                .name = try self.field(-1, "name"),
                .extensions = try self.strings(-1, "extensions"),
                .server = try self.strings(-1, "server"),
                .grammar = if (grammar.len != 0) grammar else null,
                .symbol = if (symbol.len != 0) try a.dupeSentinel(u8, symbol, 0) else null,
                .query = try self.field(-1, "highlights"),
                .query_file = if (query_file.len != 0) query_file else null,
            });
            c.lua_settop(l, 2);
        }
    }
    pub fn language(self: *const Runtime, path: []const u8) ?Language {
        const ext = std.fs.path.extension(path);
        // Preserve C's case-sensitive .c/.C distinction before the general
        // case-insensitive fallback for extensions such as .CPP.
        var exact = self.languages.items.len;
        while (exact > 0) {
            exact -= 1;
            const lang = self.languages.items[exact];
            for (lang.extensions) |suffix| if (std.mem.eql(u8, ext, suffix)) return lang;
        }
        var i = self.languages.items.len;
        while (i > 0) {
            i -= 1;
            const lang = self.languages.items[i];
            for (lang.extensions) |suffix| if (std.ascii.eqlIgnoreCase(ext, suffix)) return lang;
        }
        return null;
    }
    pub fn invoke(self: *Runtime, name: []const u8, event: bool, h: *Harness, path: ?[]const u8, events: *std.ArrayList(InputEvent), allocator: std.mem.Allocator) !void {
        const l = self.state;
        defer c.lua_settop(l, 0);
        _ = c.lua_getglobal(l, "editor");
        _ = c.lua_getfield(l, -1, "_invoke");
        _ = c.lua_pushlstring(l, name.ptr, name.len);
        c.lua_createtable(l, 0, 3);
        const text = try h.editor().buffer.bytes(allocator);
        defer allocator.free(text);
        _ = c.lua_pushlstring(l, text.ptr, text.len);
        c.lua_setfield(l, -2, "text");
        c.lua_pushinteger(l, @intCast(h.editor().cursor));
        c.lua_setfield(l, -2, "cursor");
        const filename = path orelse "";
        _ = c.lua_pushlstring(l, filename.ptr, filename.len);
        c.lua_setfield(l, -2, "path");
        c.lua_pushboolean(l, @intFromBool(event));
        if (nitro_lua_call(l, 3, 1) != c.LUA_OK) {
            self.report(string(l, -1));
            return;
        }
        for (1..c.lua_rawlen(l, -1) + 1) |i| {
            _ = c.lua_rawgeti(l, -1, @intCast(i));
            _ = c.lua_getfield(l, -1, "kind");
            const kind = string(l, -1);
            c.lua_settop(l, -2);
            _ = c.lua_getfield(l, -1, "text");
            const value = string(l, -1);
            c.lua_settop(l, -2);
            if (std.mem.eql(u8, kind, "insert")) {
                try h.editor().insertText(value);
                try h.refreshDisplay();
            } else if (std.mem.eql(u8, kind, "replace")) {
                _ = c.lua_getfield(l, -1, "start");
                const start = c.lua_tointegerx(l, -1, null);
                c.lua_settop(l, -2);
                _ = c.lua_getfield(l, -1, "finish");
                const finish = c.lua_tointegerx(l, -1, null);
                c.lua_settop(l, -2);
                const current = try h.editor().buffer.bytes(allocator);
                defer allocator.free(current);
                if (start < 0 or finish < start or finish > current.len or
                    (start < current.len and current[@intCast(start)] & 0xc0 == 0x80) or
                    (finish < current.len and current[@intCast(finish)] & 0xc0 == 0x80) or
                    !std.unicode.utf8ValidateSlice(value))
                {
                    self.report("replacement range must use valid UTF-8 byte boundaries");
                } else {
                    const ops = [_]commands.EditOp{
                        .{ .delete = .{ .start = @intCast(start), .end = @intCast(finish) } },
                        .{ .insert = .{ .at = @intCast(start), .text = value } },
                    };
                    try h.editor().applyTransaction(.{ .ops = &ops, .label = name }, .{ .undo_cursor = h.editor().cursor, .redo_cursor = @intCast(start) });
                    try h.editor().cursorTo(@intCast(start));
                    try h.refreshDisplay();
                }
            } else if (std.mem.eql(u8, kind, "notify")) {
                self.report(value);
            } else if (std.mem.eql(u8, kind, "run")) {
                if (action(value)) |input| try events.append(allocator, input) else self.report("unknown built-in action");
            }
            c.lua_settop(l, -2);
        }
    }
};
fn string(l: *c.lua_State, index: c_int) []const u8 {
    var length: usize = 0;
    const ptr = c.lua_tolstring(l, index, &length) orelse return "";
    return ptr[0..length];
}
pub fn action(name: []const u8) ?InputEvent {
    if (palette.find(name)) |command| return palette.inputEvent(command.action);
    // API-v1 compatibility aliases. New built-ins use their exact M-x name
    // through the palette lookup above.
    const names = .{
        "save file",           "open file",           "undo",                "redo",                  "request completion",
        "lsp goto definition", "lsp find references", "lsp status",          "lsp restart",           "ai edit line",
        "increase font size",  "decrease font size",  "reset font size",     "commands",              "open buffers",
        "find",                "inline ai prompt",    "chat",                "toggle file tree",      "toggle terminal",
        "new terminal tab",    "fullscreen pane",     "split pane vertical", "split pane horizontal", "close pane",
        "focus pane left",     "focus pane down",     "focus pane up",       "focus pane right",      "swap pane left",
        "swap pane down",      "close buffer",        "swap pane up",        "swap pane right",
    };
    const values = [_]InputEvent{
        .save,             .picker_files,         .undo,                .redo,                  .completion_request,
        .goto_definition,  .find_references,      .lsp_status,          .lsp_restart,           .edit_request,
        .font_increase,    .font_decrease,        .font_reset,          .palette,               .picker_buffers,
        .find_open,        .agent_inline_request, .chat_request,        .file_tree_toggle,      .terminal_toggle,
        .terminal_new_tab, .pane_fullscreen,      .pane_split_vertical, .pane_split_horizontal, .pane_close,
        .pane_focus_left,  .pane_focus_down,      .pane_focus_up,       .pane_focus_right,      .pane_swap_left,
        .pane_swap_down,   .buffer_close,         .pane_swap_up,        .pane_swap_right,
    };
    inline for (names, values) |n, value| if (std.mem.eql(u8, name, n)) return value;
    return null;
}

test "C and C++ filename policy preserves case distinction and modules" {
    var runtime = try Runtime.initWithConfig(std.testing.allocator, false);
    defer runtime.deinit();
    try std.testing.expectEqualStrings("c", runtime.language("main.c").?.name);
    try std.testing.expectEqualStrings("builtin:c", runtime.language("main.c").?.grammar.?);
    try std.testing.expectEqualStrings("builtin:c", runtime.language("include/main.h").?.grammar.?);
    try std.testing.expectEqualStrings("cpp", runtime.language("main.C").?.name);
    for ([_][]const u8{ "main.cpp", "main.CPP", "main.c++", "main.cppm", "main.ixx", "main.hpp", "main.tpp" }) |path| {
        try std.testing.expectEqualStrings("builtin:cpp", runtime.language(path).?.grammar.?);
    }
    try runtime.evaluate("editor.settings.vim = false; editor.settings.font_path = '/fonts/custom.ttf'");
    try runtime.catalog();
    try std.testing.expect(runtime.vim_configured and !runtime.vim);
    try std.testing.expectEqualStrings("/fonts/custom.ttf", runtime.font_path.?);
}

test "unknown extensions stay unregistered unless a language explicitly claims them" {
    var runtime = try Runtime.initWithConfig(std.testing.allocator, false);
    defer runtime.deinit();
    for ([_][]const u8{ "sdkconfig.ci", "sdkconfig", "main.ci", "main.c.bak", "" }) |path| {
        try std.testing.expect(runtime.language(path) == null);
    }
    try runtime.evaluate("editor.language('config', {extensions={'.ci'}, server={'config-lsp', '--stdio'}})");
    try runtime.catalog();
    const language_config = runtime.language("sdkconfig.ci").?;
    try std.testing.expectEqualStrings("config", language_config.name);
    try std.testing.expectEqualStrings("config-lsp", language_config.server[0]);
    try std.testing.expectEqualStrings("c", runtime.language("main.c").?.name);
}

test "extension command edits through undo and errors leave the document intact" {
    const a = std.testing.allocator;
    var runtime = try Runtime.initWithConfig(a, false);
    defer runtime.deinit();
    var h = Harness.init(a);
    defer h.deinit();
    var events: std.ArrayList(InputEvent) = .empty;
    defer events.deinit(a);
    try h.editor().insertText("hello");
    try runtime.evaluate(
        \\editor.command("greet", function(buffer)
        \\  editor.replace(0, #buffer.text, "welcome")
        \\end)
        \\editor.command("broken", function()
        \\  editor.insert("must not appear")
        \\  error("intentional test failure")
        \\end)
    );
    try runtime.invoke("greet", false, &h, null, &events, a);
    const edited = try h.editor().buffer.bytes(a);
    defer a.free(edited);
    try std.testing.expectEqualStrings("welcome", edited);
    try std.testing.expect(try h.editor().undo());
    try runtime.invoke("broken", false, &h, null, &events, a);
    const original = try h.editor().buffer.bytes(a);
    defer a.free(original);
    try std.testing.expectEqualStrings("hello", original);
}

test "language packages override defaults and preserve server arguments" {
    const a = std.testing.allocator;
    var runtime = try Runtime.initWithConfig(a, false);
    defer runtime.deinit();
    try std.testing.expectEqualStrings("python", runtime.language("sample.py").?.name);
    try runtime.evaluate(
        \\editor.language("custom", { extensions = {".py"}, server = {"my-server", "--stdio"} })
        \\editor.bind("Ctrl+Alt+G", "greet", {mode="normal"})
    );
    try runtime.catalog();
    const language_config = runtime.language("sample.py").?;
    try std.testing.expectEqualStrings("custom", language_config.name);
    try std.testing.expectEqualStrings("--stdio", language_config.server[1]);
    try std.testing.expectEqualStrings("normal", runtime.bindings.items[0].vim_mode);
    try std.testing.expectEqualStrings("any", runtime.bindings.items[0].language);
}

test "bindings preserve independent language and Vim scopes" {
    const a = std.testing.allocator;
    var runtime = try Runtime.initWithConfig(a, false);
    defer runtime.deinit();
    try runtime.evaluate(
        \\editor.bind("g", "lsp goto definition", {language="go", vim_mode="normal"})
        \\editor.bind("Ctrl+K", "open chat", {mode="general"})
    );
    try runtime.catalog();
    const scoped = runtime.bindings.items[0];
    try std.testing.expectEqualStrings("normal", scoped.vim_mode);
    try std.testing.expectEqualStrings("go", scoped.language);
    const general = runtime.bindings.items[1];
    try std.testing.expectEqualStrings("any", general.vim_mode);
    try std.testing.expectEqualStrings("any", general.language);
}

test "every M-x built-in resolves for editor bind and run" {
    for (palette.commands) |command| {
        try std.testing.expect(action(command.name) != null);
    }
}

test "runaway Lua callbacks stop at an instruction budget" {
    var runtime = try Runtime.initWithConfig(std.testing.allocator, false);
    defer runtime.deinit();
    try std.testing.expectError(error.ExtensionFailed, runtime.evaluate("while true do end"));
    try runtime.evaluate("editor.settings.vim = true");
    try runtime.catalog();
    try std.testing.expect(runtime.vim);
}
