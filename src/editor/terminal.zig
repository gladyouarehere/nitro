//! Headless terminal tabs and nonblocking PTY transport seams.
//!
//! `Terminal` owns tab state, bounded byte queues, and scrollback. It never
//! performs process or file syscalls. A platform adapter supplies explicit
//! nonblocking callbacks; the model only invokes those callbacks from
//! `pump`/`flushInput`, so a renderer or event loop can choose when work runs.
const std = @import("std");
const Scroll = @import("surface_scroll.zig").Scroll;

pub const default_max_tabs: usize = 9;
pub const default_scrollback_bytes: usize = 64 * 1024;
pub const default_input_bytes: usize = 16 * 1024;
pub const default_output_bytes: usize = 16 * 1024;
pub const default_history: usize = 128;
pub const max_title_bytes: usize = 64;
pub const pump_bytes: usize = 4096;

pub const Error = error{
    InvalidCapacity,
    TooManyTabs,
    TabNotFound,
    TabClosed,
    AdapterUnavailable,
    ProcessUnavailable,
    QueueFull,
    InvalidReadCount,
    InvalidWriteCount,
};

pub const Config = struct {
    max_tabs: usize = default_max_tabs,
    scrollback_bytes: usize = default_scrollback_bytes,
    input_bytes: usize = default_input_bytes,
    output_bytes: usize = default_output_bytes,
    history_entries: usize = default_history,
};

pub const SpawnRequest = struct {
    /// Borrowed strings. The adapter must consume them during the callback.
    title: []const u8 = "terminal",
    command: []const u8 = "",
    cwd: []const u8 = "",
    /// Run `command` as `bash -lc command`; blank commands still open the
    /// configured interactive shell as before.
    shell_command: bool = false,
};

pub const Process = u64;

/// Results from an adapter read. `would_block` is a normal result, not an
/// error: it means the event loop should try again later.
pub const ReadResult = union(enum) {
    would_block,
    bytes: usize,
    exited: i32,
};

/// Results from an adapter write. The adapter may consume fewer bytes than
/// supplied, but must never block in the callback.
pub const WriteResult = union(enum) {
    would_block,
    written: usize,
};

/// Process/PTY operations are deliberately callbacks rather than syscalls in
/// this module. Implementations must be nonblocking; `read` writes at most
/// `dst.len` bytes and `write` may consume a short prefix.
pub const Adapter = struct {
    ctx: *anyopaque,
    spawnFn: *const fn (ctx: *anyopaque, request: SpawnRequest) anyerror!Process,
    readFn: *const fn (ctx: *anyopaque, process: Process, dst: []u8) anyerror!ReadResult,
    writeFn: *const fn (ctx: *anyopaque, process: Process, bytes: []const u8) anyerror!WriteResult,
    closeFn: *const fn (ctx: *anyopaque, process: Process) void,
};

const ByteRing = struct {
    storage: []u8,
    head: usize = 0,
    length: usize = 0,

    fn init(allocator: std.mem.Allocator, cap: usize) !ByteRing {
        if (cap == 0) return error.InvalidCapacity;
        return .{ .storage = try allocator.alloc(u8, cap) };
    }

    fn deinit(self: *ByteRing, allocator: std.mem.Allocator) void {
        allocator.free(self.storage);
        self.* = undefined;
    }

    fn capacity(self: *const ByteRing) usize {
        return self.storage.len;
    }

    fn freeSpace(self: *const ByteRing) usize {
        return self.storage.len - self.length;
    }

    fn push(self: *ByteRing, bytes: []const u8) !void {
        if (bytes.len > self.freeSpace()) return error.QueueFull;
        var left = bytes;
        while (left.len != 0) {
            const tail = (self.head + self.length) % self.storage.len;
            const n = @min(left.len, self.storage.len - tail);
            @memcpy(self.storage[tail .. tail + n], left[0..n]);
            self.length += n;
            left = left[n..];
        }
    }

    /// Appends while retaining only the newest `capacity()` bytes. This is
    /// the intentional bounded-scrollback eviction policy.
    fn pushDroppingOldest(self: *ByteRing, bytes: []const u8) void {
        if (bytes.len >= self.storage.len) {
            const kept = bytes[bytes.len - self.storage.len ..];
            @memcpy(self.storage, kept);
            self.head = 0;
            self.length = self.storage.len;
            return;
        }
        const excess = bytes.len -| self.freeSpace();
        if (excess != 0) self.discard(excess);
        self.push(bytes) catch unreachable;
    }

    fn discard(self: *ByteRing, count: usize) void {
        const n = @min(count, self.length);
        self.head = (self.head + n) % self.storage.len;
        self.length -= n;
    }

    fn last(self: *const ByteRing) ?u8 {
        if (self.length == 0) return null;
        const index = (self.head + self.length - 1) % self.storage.len;
        return self.storage[index];
    }

    fn discardLast(self: *ByteRing, count: usize) void {
        self.length -|= @min(count, self.length);
    }

    fn peek(self: *const ByteRing, dst: []u8) usize {
        const n = @min(dst.len, self.length);
        if (n == 0) return 0;
        const first = @min(n, self.storage.len - self.head);
        @memcpy(dst[0..first], self.storage[self.head .. self.head + first]);
        if (first < n) @memcpy(dst[first..n], self.storage[0 .. n - first]);
        return n;
    }

    fn peekTail(self: *const ByteRing, dst: []u8) usize {
        const n = @min(dst.len, self.length);
        if (n == 0) return 0;
        const start = (self.head + self.length - n) % self.storage.len;
        const first = @min(n, self.storage.len - start);
        @memcpy(dst[0..first], self.storage[start .. start + first]);
        if (first < n) @memcpy(dst[first..n], self.storage[0 .. n - first]);
        return n;
    }

    fn discardAll(self: *ByteRing) void {
        self.head = 0;
        self.length = 0;
    }
};

pub const Tab = struct {
    id: usize,
    title_buf: [max_title_bytes]u8 = undefined,
    title_len: usize = 0,
    open: bool = true,
    process: ?Process = null,
    exited: ?i32 = null,
    input: ByteRing,
    output: ByteRing,
    scrollback_ring: ByteRing,
    ansi_state: AnsiState = .normal,
    /// Number of visible cells on the current logical output line. This is
    /// deliberately small terminal emulation: it lets PTY echo sequences for
    /// Backspace remove the character the user just erased from the view.
    line_cells: usize = 0,
    carriage_returned: bool = false,
    scrollback_generation: u64 = 0,
    /// Distance from the newest output, in pixels. Zero follows live output.
    scroll: Scroll = .{},

    fn init(allocator: std.mem.Allocator, id: usize, tab_title: []const u8, config: Config) !Tab {
        var tab = Tab{
            .id = id,
            .input = .{ .storage = &.{} },
            .output = .{ .storage = &.{} },
            .scrollback_ring = .{ .storage = &.{} },
        };
        errdefer {
            if (tab.input.storage.len != 0) tab.input.deinit(allocator);
            if (tab.output.storage.len != 0) tab.output.deinit(allocator);
            if (tab.scrollback_ring.storage.len != 0) tab.scrollback_ring.deinit(allocator);
        }
        tab.input = try ByteRing.init(allocator, config.input_bytes);
        tab.output = try ByteRing.init(allocator, config.output_bytes);
        tab.scrollback_ring = try ByteRing.init(allocator, config.scrollback_bytes);
        tab.setTitle(tab_title);
        return tab;
    }

    fn deinit(self: *Tab, allocator: std.mem.Allocator) void {
        self.input.deinit(allocator);
        self.output.deinit(allocator);
        self.scrollback_ring.deinit(allocator);
    }

    fn setTitle(self: *Tab, tab_title: []const u8) void {
        self.title_len = @min(tab_title.len, max_title_bytes);
        @memcpy(self.title_buf[0..self.title_len], tab_title[0..self.title_len]);
    }

    /// Reuse a completed process tab for another short-lived command. Shell
    /// commands are intentionally kept visible after they exit, but they
    /// should not consume one of the finite tab slots forever.
    fn resetForProcess(self: *Tab, tab_title: []const u8, process: Process) void {
        self.setTitle(tab_title);
        self.open = true;
        self.process = process;
        self.exited = null;
        self.input.discardAll();
        self.output.discardAll();
        self.scrollback_ring.discardAll();
        self.scroll.spring.snap(0);
        self.ansi_state = .normal;
        self.line_cells = 0;
        self.carriage_returned = false;
        self.scrollback_generation +%= 1;
    }

    pub fn title(self: *const Tab) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn inputLen(self: *const Tab) usize {
        return self.input.length;
    }

    pub fn outputLen(self: *const Tab) usize {
        return self.output.length;
    }

    pub fn scrollbackLen(self: *const Tab) usize {
        return self.scrollback_ring.length;
    }

    pub fn scrollbackGeneration(self: *const Tab) u64 {
        return self.scrollback_generation;
    }

    /// Copies the oldest available scrollback bytes into `dst` and returns the
    /// number copied. No allocation is performed.
    pub fn copyScrollback(self: *const Tab, dst: []u8) usize {
        return self.scrollback_ring.peek(dst);
    }

    pub fn scrollbackLineCount(self: *const Tab) usize {
        var count: usize = 1;
        for (0..self.scrollback_ring.length) |index| {
            if (self.scrollbackByte(index) == '\n') count += 1;
        }
        return count;
    }

    fn scrollbackByte(self: *const Tab, index: usize) u8 {
        return self.scrollback_ring.storage[(self.scrollback_ring.head + index) % self.scrollback_ring.storage.len];
    }

    /// Copies only the requested logical rows, including ring wraparound.
    /// Unlike a byte tail, this can reach the entire retained history. Long
    /// lines are clipped to dst, with a UTF-8-safe end, never allocated.
    pub fn copyScrollbackRows(self: *const Tab, dst: []u8, first: usize, rows: usize) usize {
        var row: usize = 0;
        var n: usize = 0;
        for (0..self.scrollback_ring.length) |index| {
            const byte = self.scrollbackByte(index);
            if (row >= first and row - first < rows) {
                if (n == dst.len) {
                    while (n > 0 and dst[n - 1] & 0xc0 == 0x80) n -= 1;
                    if (n > 0 and dst[n - 1] >= 0xc0) n -= 1;
                    return n;
                }
                // The oldest retained bytes can start inside a UTF-8 glyph.
                if (n != 0 or byte & 0xc0 != 0x80) {
                    dst[n] = byte;
                    n += 1;
                }
            }
            if (byte == '\n') row += 1;
            if (row >= first + rows) break;
        }
        return n;
    }

    /// Copies the newest available scrollback bytes into `dst` without
    /// allocating. The renderer uses this tail so old shell output is not
    /// shaped on every frame.
    pub fn copyScrollbackTail(self: *const Tab, dst: []u8) usize {
        return self.scrollback_ring.peekTail(dst);
    }

    /// Copies pending output bytes and consumes them. No allocation is needed.
    pub fn drainOutput(self: *Tab, dst: []u8) usize {
        const n = self.output.peek(dst);
        self.output.discard(n);
        return n;
    }

    /// Copies pending input without consuming it; `flushInput` owns delivery.
    pub fn peekInput(self: *const Tab, dst: []u8) usize {
        return self.input.peek(dst);
    }

    fn removeLastCell(self: *Tab) bool {
        if (self.line_cells == 0) return false;
        if (self.scrollback_ring.last()) |last| if (last == '\n') return false;

        // A terminal backspace erases one display cell. Walk over UTF-8
        // continuation bytes so non-ASCII shell input is removed atomically.
        var remove: usize = 1;
        while (remove < self.scrollback_ring.length) {
            const index = (self.scrollback_ring.head + self.scrollback_ring.length - remove) % self.scrollback_ring.storage.len;
            if ((self.scrollback_ring.storage[index] & 0xc0) != 0x80) break;
            remove += 1;
        }
        self.scrollback_ring.discardLast(remove);
        self.line_cells -= 1;
        return true;
    }

    fn clearCurrentLine(self: *Tab) bool {
        var removed = false;
        while (self.scrollback_ring.last()) |last| {
            if (last == '\n') break;
            self.scrollback_ring.discardLast(1);
            removed = true;
        }
        self.line_cells = 0;
        self.carriage_returned = false;
        return removed;
    }

    fn appendCleanOutput(self: *Tab, bytes: []const u8) bool {
        var changed = false;
        for (bytes) |byte| {
            switch (self.ansi_state) {
                .normal => switch (byte) {
                    0x1b => self.ansi_state = .escape,
                    '\n' => {
                        self.scrollback_ring.pushDroppingOldest("\n");
                        self.line_cells = 0;
                        self.carriage_returned = false;
                        changed = true;
                    },
                    '\r' => {
                        // Shells redraw an input line with carriage-return,
                        // Preserve CRLF output (`text\r\n`), but remember a
                        // carriage return so the next printable character
                        // replaces the current line. Shell redraws commonly
                        // use CR followed by CSI K or replacement text.
                        self.line_cells = 0;
                        self.carriage_returned = true;
                    },
                    '\t' => {
                        if (self.carriage_returned and self.clearCurrentLine()) changed = true;
                        self.scrollback_ring.pushDroppingOldest("    ");
                        self.line_cells += 4;
                        self.carriage_returned = false;
                        changed = true;
                    },
                    0x20...0x7e, 0x80...0xff => {
                        if (self.carriage_returned and self.clearCurrentLine()) changed = true;
                        self.scrollback_ring.pushDroppingOldest(&.{byte});
                        self.line_cells += 1;
                        self.carriage_returned = false;
                        changed = true;
                    },
                    0x08, 0x7f => {
                        if (self.removeLastCell()) changed = true;
                    },
                    else => {},
                },
                .escape => switch (byte) {
                    '[' => self.ansi_state = .csi,
                    ']' => self.ansi_state = .osc,
                    else => self.ansi_state = .normal,
                },
                .csi => {
                    if (byte >= 0x40 and byte <= 0x7e) {
                        // Readline and many shells use CR + CSI K while
                        // redrawing an edited command line. A CSI K after
                        // Backspace is already at the end of our shortened
                        // line, so clearing the whole line there would erase
                        // the prompt and the surviving command prefix.
                        if (byte == 'K' and self.carriage_returned and self.clearCurrentLine()) changed = true;
                        self.ansi_state = .normal;
                    }
                    if (byte == 0x1b) self.ansi_state = .escape;
                },
                .osc => switch (byte) {
                    0x07 => self.ansi_state = .normal,
                    0x1b => self.ansi_state = .osc_escape,
                    else => {},
                },
                .osc_escape => {
                    if (byte == '\\') {
                        self.ansi_state = .normal;
                    } else if (byte == 0x1b) {
                        self.ansi_state = .osc_escape;
                    } else {
                        self.ansi_state = .osc;
                    }
                },
            }
        }
        if (changed) self.scrollback_generation +%= 1;
        return changed;
    }
};

const ActionKind = enum { open, close, reopen };
const Action = struct {
    kind: ActionKind,
    tab_id: usize,
    before_active: ?usize,
    after_active: ?usize,
    before_open: bool,
    after_open: bool,
};

pub const Key = union(enum) {
    plain: u8,
    ctrl: u8,
    meta: u8,
};

pub const KeyAction = enum { ignored, toggled_visibility, opened_tab, selected_tab };

pub const ReadStatus = enum { idle, bytes, exited };

pub const Pump = struct {
    read: ReadStatus,
    written: usize = 0,
};

/// Escape/control bytes are parsed before terminal output reaches the glyph
/// shaper. The current view is line-oriented, so it renders a clean bounded
/// scrollback stream rather than pretending to be a full screen emulator.
const AnsiState = enum {
    normal,
    escape,
    csi,
    osc,
    osc_escape,
};

pub const Terminal = struct {
    allocator: std.mem.Allocator,
    config: Config,
    tabs: std.ArrayList(Tab) = .empty,
    undo_stack: std.ArrayList(Action) = .empty,
    redo_stack: std.ArrayList(Action) = .empty,
    adapter: ?Adapter = null,
    active_id: ?usize = null,
    visible: bool = false,
    focused: bool = false,

    pub fn init(allocator: std.mem.Allocator, config: Config) !Terminal {
        if (config.max_tabs == 0 or config.scrollback_bytes == 0 or config.input_bytes == 0 or config.output_bytes == 0 or config.history_entries == 0) return error.InvalidCapacity;
        return .{ .allocator = allocator, .config = config };
    }

    pub fn deinit(self: *Terminal) void {
        if (self.adapter) |adapter| {
            for (self.tabs.items) |*tab| if (tab.process != null) {
                adapter.closeFn(adapter.ctx, tab.process.?);
                tab.process = null;
            };
        }
        for (self.tabs.items) |*tab| tab.deinit(self.allocator);
        self.tabs.deinit(self.allocator);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
    }

    pub fn setAdapter(self: *Terminal, adapter: Adapter) void {
        self.adapter = adapter;
    }

    pub fn tabCount(self: *const Terminal) usize {
        var count: usize = 0;
        for (self.tabs.items) |tab| {
            if (tab.open) count += 1;
        }
        return count;
    }

    pub fn tabCapacity(self: *const Terminal) usize {
        return self.config.max_tabs;
    }

    pub fn tabAt(self: *Terminal, id: usize) !*Tab {
        if (id >= self.tabs.items.len) return error.TabNotFound;
        return &self.tabs.items[id];
    }

    pub fn activeTab(self: *Terminal) ?*Tab {
        const id = self.active_id orelse return null;
        if (id >= self.tabs.items.len or !self.tabs.items[id].open) return null;
        return &self.tabs.items[id];
    }

    pub fn activeTabId(self: *const Terminal) ?usize {
        return self.active_id;
    }

    pub fn isVisible(self: *const Terminal) bool {
        return self.visible;
    }

    pub fn isFocused(self: *const Terminal) bool {
        return self.focused;
    }

    /// M-m toggles terminal presentation and focus together. Showing always
    /// focuses the active terminal; hiding releases terminal focus.
    pub fn toggleVisibility(self: *Terminal) void {
        self.visible = !self.visible;
        self.focused = self.visible;
    }

    fn firstOpen(self: *const Terminal) ?usize {
        for (self.tabs.items) |tab| if (tab.open) return tab.id;
        return null;
    }

    fn nextOpenAfter(self: *const Terminal, id: usize) ?usize {
        var i = id + 1;
        while (i < self.tabs.items.len) : (i += 1) if (self.tabs.items[i].open) return i;
        i = 0;
        while (i < id and i < self.tabs.items.len) : (i += 1) if (self.tabs.items[i].open) return i;
        return null;
    }

    fn record(self: *Terminal, action: Action) !void {
        try self.undo_stack.append(self.allocator, action);
        self.redo_stack.clearRetainingCapacity();
        if (self.undo_stack.items.len > self.config.history_entries) {
            _ = self.undo_stack.orderedRemove(0);
        }
    }

    fn setTabState(self: *Terminal, action: Action, forward: bool) void {
        const open = if (forward) action.after_open else action.before_open;
        const active = if (forward) action.after_active else action.before_active;
        self.tabs.items[action.tab_id].open = open;
        self.active_id = active;
        if (self.active_id == null) self.active_id = self.firstOpen();
    }

    pub fn openTab(self: *Terminal, title: []const u8) !usize {
        if (self.tabs.items.len >= self.config.max_tabs) return error.TooManyTabs;
        const id = self.tabs.items.len;
        var tab = try Tab.init(self.allocator, id, title, self.config);
        self.tabs.append(self.allocator, tab) catch |err| {
            tab.deinit(self.allocator);
            return err;
        };
        const before = self.active_id;
        const action = Action{ .kind = .open, .tab_id = id, .before_active = before, .after_active = id, .before_open = false, .after_open = true };
        self.active_id = id;
        self.record(action) catch |err| {
            var removed = self.tabs.pop().?;
            removed.deinit(self.allocator);
            self.active_id = before;
            return err;
        };
        return id;
    }

    pub fn openProcessTab(self: *Terminal, request: SpawnRequest) !usize {
        const adapter = self.adapter orelse return error.AdapterUnavailable;
        var reusable: ?usize = null;
        for (self.tabs.items) |tab| {
            if (tab.process == null and (tab.exited != null or !tab.open)) {
                reusable = tab.id;
                break;
            }
        }
        if (reusable == null and self.tabs.items.len >= self.config.max_tabs) return error.TooManyTabs;
        const process = try adapter.spawnFn(adapter.ctx, request);
        errdefer adapter.closeFn(adapter.ctx, process);
        if (reusable) |id| {
            if (self.tabs.items[id].open) {
                try self.selectTab(id);
            } else {
                try self.reopenTab(id);
            }
            self.tabs.items[id].resetForProcess(request.title, process);
            return id;
        }
        const id = try self.openTab(request.title);
        self.tabs.items[id].process = process;
        return id;
    }

    pub fn attachProcess(self: *Terminal, id: usize, process: Process) !void {
        const tab = try self.tabAt(id);
        if (!tab.open) return error.TabClosed;
        tab.process = process;
        tab.exited = null;
    }

    pub fn closeTab(self: *Terminal, id: usize) !void {
        if (id >= self.tabs.items.len) return error.TabNotFound;
        if (!self.tabs.items[id].open) return error.TabClosed;
        const before = self.active_id;
        const after = if (before == id) self.nextOpenAfter(id) else before;
        const action = Action{ .kind = .close, .tab_id = id, .before_active = before, .after_active = after, .before_open = true, .after_open = false };
        self.tabs.items[id].open = false;
        self.active_id = after;
        if (self.active_id == null) self.active_id = self.firstOpen();
        self.record(action) catch |err| {
            self.tabs.items[id].open = true;
            self.active_id = before;
            return err;
        };
    }

    /// Reopens a previously closed tab as a new undoable action. Unlike undo,
    /// this is an explicit user operation and selects the reopened tab.
    pub fn reopenTab(self: *Terminal, id: usize) !void {
        if (id >= self.tabs.items.len) return error.TabNotFound;
        if (self.tabs.items[id].open) return error.TabClosed;
        const before = self.active_id;
        const action = Action{ .kind = .reopen, .tab_id = id, .before_active = before, .after_active = id, .before_open = false, .after_open = true };
        self.tabs.items[id].open = true;
        self.active_id = id;
        self.record(action) catch |err| {
            self.tabs.items[id].open = false;
            self.active_id = before;
            return err;
        };
    }

    pub fn selectTab(self: *Terminal, id: usize) !void {
        if (id >= self.tabs.items.len) return error.TabNotFound;
        if (!self.tabs.items[id].open) return error.TabClosed;
        self.active_id = id;
    }

    /// Selects the `ordinal`th open tab, where ordinal is zero based.
    pub fn selectTabOrdinal(self: *Terminal, ordinal: usize) !void {
        var n: usize = 0;
        for (self.tabs.items) |tab| {
            if (!tab.open) continue;
            if (n == ordinal) return self.selectTab(tab.id);
            n += 1;
        }
        return error.TabNotFound;
    }

    pub fn canUndo(self: *const Terminal) bool {
        return self.undo_stack.items.len != 0;
    }

    pub fn canRedo(self: *const Terminal) bool {
        return self.redo_stack.items.len != 0;
    }

    pub fn undo(self: *Terminal) !bool {
        if (self.undo_stack.items.len == 0) return false;
        try self.redo_stack.ensureUnusedCapacity(self.allocator, 1);
        const action = self.undo_stack.pop().?;
        self.setTabState(action, false);
        self.redo_stack.appendAssumeCapacity(action);
        return true;
    }

    pub fn redo(self: *Terminal) !bool {
        if (self.redo_stack.items.len == 0) return false;
        try self.undo_stack.ensureUnusedCapacity(self.allocator, 1);
        const action = self.redo_stack.pop().?;
        self.setTabState(action, true);
        self.undo_stack.appendAssumeCapacity(action);
        return true;
    }

    /// Handles only terminal-global shortcuts. Other key events are ignored
    /// and should continue through the editor's normal key routing.
    pub fn handleKey(self: *Terminal, key: Key) !KeyAction {
        return switch (key) {
            .meta => |ch| if (ch == 'm' or ch == 'M') blk: {
                self.toggleVisibility();
                break :blk .toggled_visibility;
            } else if (ch >= '1' and ch <= '9') blk: {
                self.selectTabOrdinal(ch - '1') catch return .ignored;
                break :blk .selected_tab;
            } else .ignored,
            .ctrl => |ch| if (ch == 't' or ch == 'T') blk: {
                _ = try self.openTab("terminal");
                break :blk .opened_tab;
            } else .ignored,
            .plain => .ignored,
        };
    }

    pub fn enqueueInput(self: *Terminal, id: usize, bytes: []const u8) !void {
        const tab = try self.tabAt(id);
        if (!tab.open) return error.TabClosed;
        try tab.input.push(bytes);
    }

    pub fn enqueueInputActive(self: *Terminal, bytes: []const u8) !void {
        const id = self.active_id orelse return error.TabNotFound;
        return self.enqueueInput(id, bytes);
    }

    /// Attempts one nonblocking write. `would_block` leaves input queued for
    /// a later tick; no wait, sleep, or syscall occurs in this method.
    pub fn flushInput(self: *Terminal, id: usize) !usize {
        const adapter = self.adapter orelse return error.AdapterUnavailable;
        const tab = try self.tabAt(id);
        if (!tab.open) return error.TabClosed;
        const process = tab.process orelse return error.ProcessUnavailable;
        var input_buf: [pump_bytes]u8 = undefined;
        const pending = tab.input.peek(&input_buf);
        if (pending == 0) return 0;
        return switch (try adapter.writeFn(adapter.ctx, process, input_buf[0..pending])) {
            .would_block => 0,
            .written => |n| {
                if (n > pending) return error.InvalidWriteCount;
                tab.input.discard(n);
                return n;
            },
        };
    }

    /// Performs one nonblocking read and queues its bytes for rendering or
    /// consumption. Scrollback intentionally evicts its oldest bytes at its
    /// configured bound.
    pub fn pollOutput(self: *Terminal, id: usize) !ReadStatus {
        const adapter = self.adapter orelse return error.AdapterUnavailable;
        const tab = try self.tabAt(id);
        if (!tab.open) return error.TabClosed;
        const process = tab.process orelse return error.ProcessUnavailable;
        var output_buf: [pump_bytes]u8 = undefined;
        const free = @min(output_buf.len, tab.output.freeSpace());
        if (free == 0) return error.QueueFull;
        return switch (try adapter.readFn(adapter.ctx, process, output_buf[0..free])) {
            .would_block => .idle,
            .exited => |status| blk: {
                tab.exited = status;
                tab.process = null;
                break :blk .exited;
            },
            .bytes => |n| blk: {
                if (n > free) return error.InvalidReadCount;
                try tab.output.push(output_buf[0..n]);
                _ = tab.appendCleanOutput(output_buf[0..n]);
                break :blk .bytes;
            },
        };
    }

    /// Attempts one write followed by one read. A caller may invoke this once
    /// per event-loop tick; both operations remain nonblocking.
    pub fn pump(self: *Terminal, id: usize) !Pump {
        const written = try self.flushInput(id);
        return .{ .read = try self.pollOutput(id), .written = written };
    }

    /// Discards bytes already copied into the active transport queue. The
    /// queue is retained for adapter consumers and tests, while the editor's
    /// renderer consumes the sanitized scrollback instead.
    pub fn drainOutput(self: *Terminal, id: usize, dst: []u8) !usize {
        return (try self.tabAt(id)).drainOutput(dst);
    }
};

test "terminal tabs, selection, and close reopen undo" {
    var terminal = try Terminal.init(std.testing.allocator, .{ .max_tabs = 4, .history_entries = 16, .scrollback_bytes = 32, .input_bytes = 16, .output_bytes = 16 });
    defer terminal.deinit();
    const first = try terminal.openTab("one");
    const second = try terminal.openTab("two");
    try std.testing.expectEqual(second, terminal.activeTabId().?);
    try terminal.selectTab(first);
    try terminal.closeTab(first);
    try std.testing.expectEqual(@as(usize, 1), terminal.tabCount());
    try std.testing.expectEqual(second, terminal.activeTabId().?);
    _ = try terminal.undo();
    try std.testing.expectEqual(@as(usize, 2), terminal.tabCount());
    try std.testing.expectEqual(first, terminal.activeTabId().?);
    _ = try terminal.redo();
    try std.testing.expectEqual(@as(usize, 1), terminal.tabCount());
    try terminal.reopenTab(first);
    try std.testing.expectEqual(@as(usize, 2), terminal.tabCount());
    try std.testing.expectEqual(first, terminal.activeTabId().?);
    _ = try terminal.undo();
    try std.testing.expectEqual(@as(usize, 1), terminal.tabCount());
}

test "M-m toggles visibility and focus and shortcuts create/select tabs" {
    var terminal = try Terminal.init(std.testing.allocator, .{ .max_tabs = 12, .history_entries = 32, .scrollback_bytes = 8, .input_bytes = 8, .output_bytes = 8 });
    defer terminal.deinit();
    try std.testing.expectEqual(KeyAction.toggled_visibility, try terminal.handleKey(.{ .meta = 'm' }));
    try std.testing.expect(terminal.isVisible() and terminal.isFocused());
    try std.testing.expectEqual(KeyAction.toggled_visibility, try terminal.handleKey(.{ .meta = 'm' }));
    try std.testing.expect(!terminal.isVisible() and !terminal.isFocused());
    for (0..3) |_| _ = try terminal.handleKey(.{ .ctrl = 't' });
    try std.testing.expectEqual(@as(usize, 3), terminal.tabCount());
    try std.testing.expectEqual(KeyAction.selected_tab, try terminal.handleKey(.{ .meta = '1' }));
    try std.testing.expectEqual(@as(usize, 0), terminal.activeTabId().?);
}

test "input and output queues use nonblocking adapter callbacks" {
    const Fake = struct {
        output: []const u8,
        writes: usize = 0,
        closed: usize = 0,

        fn spawn(_: *anyopaque, _: SpawnRequest) anyerror!Process {
            return 7;
        }
        fn read(ctx: *anyopaque, _: Process, dst: []u8) anyerror!ReadResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const n = @min(dst.len, self.output.len);
            if (n == 0) return .would_block;
            @memcpy(dst[0..n], self.output[0..n]);
            self.output = self.output[n..];
            return .{ .bytes = n };
        }
        fn write(ctx: *anyopaque, _: Process, bytes: []const u8) anyerror!WriteResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.writes += bytes.len;
            return .{ .written = bytes.len };
        }
        fn close(ctx: *anyopaque, _: Process) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.closed += 1;
        }
    };
    var fake = Fake{ .output = "pong" };
    var terminal = try Terminal.init(std.testing.allocator, .{ .scrollback_bytes = 8, .input_bytes = 8, .output_bytes = 8 });
    terminal.setAdapter(.{ .ctx = &fake, .spawnFn = Fake.spawn, .readFn = Fake.read, .writeFn = Fake.write, .closeFn = Fake.close });
    const id = try terminal.openProcessTab(.{ .title = "pty" });
    try terminal.enqueueInput(id, "ping");
    const result = try terminal.pump(id);
    try std.testing.expectEqual(@as(usize, 4), result.written);
    try std.testing.expectEqual(@as(usize, 4), (try terminal.tabAt(id)).outputLen());
    var out: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), (try terminal.tabAt(id)).drainOutput(&out));
    try std.testing.expectEqualStrings("pong", out[0..4]);
    try std.testing.expectEqual(@as(usize, 4), fake.writes);
    terminal.deinit();
    try std.testing.expectEqual(@as(usize, 1), fake.closed);
}

test "scrollback viewport reaches old rows across ring wrap and preserves tab offsets" {
    var terminal = try Terminal.init(std.testing.allocator, .{ .scrollback_bytes = 24 });
    defer terminal.deinit();
    const first = try terminal.openTab("one");
    const second = try terminal.openTab("two");
    const tab = try terminal.tabAt(first);
    tab.scrollback_ring.pushDroppingOldest("discard\n000\n111\n222\n333\n444\n");
    try std.testing.expectEqual(@as(usize, 7), tab.scrollbackLineCount());
    var output: [32]u8 = undefined;
    const n = tab.copyScrollbackRows(&output, 1, 2);
    try std.testing.expectEqualStrings("000\n111\n", output[0..n]);
    tab.scroll.wheel(-2, 30, 210, 60);
    try std.testing.expectEqual(@as(f32, 150), tab.scroll.spring.target);
    try std.testing.expectEqual(@as(f32, 0), (try terminal.tabAt(second)).scroll.spring.target);
}

test "scrollback viewport clips partial UTF-8 bytes after eviction" {
    var terminal = try Terminal.init(std.testing.allocator, .{ .scrollback_bytes = 4 });
    defer terminal.deinit();
    const id = try terminal.openTab("one");
    const tab = try terminal.tabAt(id);
    tab.scrollback_ring.pushDroppingOldest("αβ\nx\n");
    var output: [8]u8 = undefined;
    const n = tab.copyScrollbackRows(&output, 0, 3);
    try std.testing.expect(std.unicode.utf8ValidateSlice(output[0..n]));
    try std.testing.expectEqualStrings("\nx\n", output[0..n]);
}

test "scrollback retains a bounded newest tail" {
    var terminal = try Terminal.init(std.testing.allocator, .{ .scrollback_bytes = 5, .input_bytes = 8, .output_bytes = 16 });
    defer terminal.deinit();
    const id = try terminal.openTab("log");
    terminal.tabs.items[id].scrollback_ring.pushDroppingOldest("abc");
    terminal.tabs.items[id].scrollback_ring.pushDroppingOldest("defghi");
    var bytes: [8]u8 = undefined;
    const n = terminal.tabs.items[id].copyScrollback(&bytes);
    try std.testing.expectEqual(@as(usize, 5), n);
    try std.testing.expectEqualStrings("efghi", bytes[0..n]);
}

test "terminal scrollback strips ANSI controls and exposes newest tail" {
    const Fake = struct {
        output: []const u8,

        fn spawn(_: *anyopaque, _: SpawnRequest) anyerror!Process {
            return 9;
        }
        fn read(ctx: *anyopaque, _: Process, dst: []u8) anyerror!ReadResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const n = @min(dst.len, self.output.len);
            if (n == 0) return .would_block;
            @memcpy(dst[0..n], self.output[0..n]);
            self.output = self.output[n..];
            return .{ .bytes = n };
        }
        fn write(_: *anyopaque, _: Process, _: []const u8) anyerror!WriteResult {
            return .would_block;
        }
        fn close(_: *anyopaque, _: Process) void {}
    };

    var fake = Fake{ .output = "\x1b[32mgreen\x1b[0m\r\nnext\tline\x07\x1b]0;title\x07" };
    var terminal = try Terminal.init(std.testing.allocator, .{ .scrollback_bytes = 64, .output_bytes = 128 });
    defer terminal.deinit();
    terminal.setAdapter(.{ .ctx = &fake, .spawnFn = Fake.spawn, .readFn = Fake.read, .writeFn = Fake.write, .closeFn = Fake.close });
    const id = try terminal.openProcessTab(.{ .title = "pty" });
    try std.testing.expectEqual(@as(u64, 0), (try terminal.tabAt(id)).scrollbackGeneration());
    try std.testing.expectEqual(ReadStatus.bytes, try terminal.pollOutput(id));
    const tab = try terminal.tabAt(id);
    var bytes: [64]u8 = undefined;
    const n = tab.copyScrollbackTail(&bytes);
    try std.testing.expectEqualStrings("green\nnext    line", bytes[0..n]);
    try std.testing.expect(tab.scrollbackGeneration() != 0);
}

test "terminal scrollback applies shell erase echoes to the current line" {
    var terminal = try Terminal.init(std.testing.allocator, .{ .scrollback_bytes = 64, .output_bytes = 64 });
    defer terminal.deinit();
    const id = try terminal.openTab("pty");
    const tab = &terminal.tabs.items[id];

    // ECHOE commonly renders one Backspace as BS, SPACE, BS. The displayed
    // command must end up as "ab", not "ab ", after erasing the c cell.
    try std.testing.expect(tab.appendCleanOutput("abc\x08 \x08\n"));
    var bytes: [64]u8 = undefined;
    const n = tab.copyScrollback(&bytes);
    try std.testing.expectEqualStrings("ab\n", bytes[0..n]);

    // Readline redraws a line with CR + CSI K; do not leave the old command
    // under the replacement text.
    try std.testing.expect(tab.appendCleanOutput("stale\r\x1b[Kfresh"));
    const m = tab.copyScrollback(&bytes);
    try std.testing.expectEqualStrings("ab\nfresh", bytes[0..m]);

    try std.testing.expect(tab.appendCleanOutput("old\rnew"));
    const k = tab.copyScrollback(&bytes);
    try std.testing.expectEqualStrings("ab\nnew", bytes[0..k]);

    // Bash's word erase is echoed as backspaces followed by CSI K. The
    // surviving prompt and command prefix must remain visible.
    try std.testing.expect(tab.appendCleanOutput("$ printf ABC\x08\x08\x08\x1b[KD"));
    const q = tab.copyScrollback(&bytes);
    try std.testing.expectEqualStrings("ab\nnew$ printf D", bytes[0..q]);
}

test "scrollback generation ignores control-only output" {
    const Fake = struct {
        output: []const u8,

        fn spawn(_: *anyopaque, _: SpawnRequest) anyerror!Process {
            return 10;
        }
        fn read(ctx: *anyopaque, _: Process, dst: []u8) anyerror!ReadResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.output.len == 0) return .would_block;
            @memcpy(dst[0..self.output.len], self.output);
            const n = self.output.len;
            self.output = "";
            return .{ .bytes = n };
        }
        fn write(_: *anyopaque, _: Process, _: []const u8) anyerror!WriteResult {
            return .would_block;
        }
        fn close(_: *anyopaque, _: Process) void {}
    };

    var fake = Fake{ .output = "\x1b[2K\x1b[H\r\x08\x07" };
    var terminal = try Terminal.init(std.testing.allocator, .{ .scrollback_bytes = 32, .output_bytes = 32 });
    defer terminal.deinit();
    terminal.setAdapter(.{ .ctx = &fake, .spawnFn = Fake.spawn, .readFn = Fake.read, .writeFn = Fake.write, .closeFn = Fake.close });
    const id = try terminal.openProcessTab(.{});
    _ = try terminal.pollOutput(id);
    try std.testing.expectEqual(@as(u64, 0), (try terminal.tabAt(id)).scrollbackGeneration());
    try std.testing.expectEqual(@as(usize, 0), (try terminal.tabAt(id)).scrollbackLen());
}
