//! Windows ConPTY transport for `terminal.Adapter`.
//!
//! ConPTY requires synchronous pipe handles, while the terminal model's
//! callbacks are forbidden from blocking the frame owner. Each child therefore
//! owns one blocking reader and writer thread. They exchange bytes with the
//! frame thread through fixed-capacity SPSC byte rings; spawn is the only path
//! that allocates. A third worker waits for child exit and closes the
//! pseudoconsole while the reader continues draining it, as required to avoid
//! ConPTY's documented close/output deadlock.

const std = @import("std");
const builtin = @import("builtin");
const terminal = @import("terminal.zig");
const windows = std.os.windows;

pub const max_processes: usize = 32;
pub const max_command_bytes: usize = 4096;
pub const max_cwd_bytes: usize = 4096;
pub const max_read_bytes: usize = 4096;
pub const max_write_bytes: usize = 4096;

const input_capacity: usize = 16 * 1024;
const output_capacity: usize = 64 * 1024;
const max_shell_encoded_bytes: usize = @divTrunc(max_command_bytes * 2 + 2, 3) * 4;
const max_command_text_bytes: usize = max_shell_encoded_bytes + 128;
const initial_columns: i16 = 120;
const initial_rows: i16 = 30;

const wait_infinite: windows.DWORD = 0xffff_ffff;
const file_attribute_directory: windows.DWORD = 0x10;
const proc_thread_attribute_pseudoconsole: usize = 0x0002_0016;

pub const Error = error{
    UnsupportedPlatform,
    InvalidCommand,
    CommandTooLarge,
    InvalidCwd,
    CwdTooLarge,
    TooManyProcesses,
    ProcessUnavailable,
    SystemCallFailed,
    ProcessExited,
    ConPtyUnavailable,
};

const Coord = extern struct {
    x: i16,
    y: i16,
};

const StartupInfoExW = extern struct {
    startup_info: windows.STARTUPINFOW,
    attribute_list: ?*anyopaque,
};

comptime {
    // Nitro's Windows target is x64. Pin the two hand-written ABI types that
    // cross the Kernel32 boundary so a Zig std layout change fails at build
    // time instead of corrupting CreateProcessW's attribute-list pointer.
    if (builtin.os.tag == .windows) {
        std.debug.assert(@sizeOf(Coord) == 4);
        std.debug.assert(@offsetOf(StartupInfoExW, "attribute_list") == 104);
        std.debug.assert(@sizeOf(StartupInfoExW) == 112);
    }
}

extern "kernel32" fn CreatePipe(
    read_pipe: *windows.HANDLE,
    write_pipe: *windows.HANDLE,
    attributes: ?*windows.SECURITY_ATTRIBUTES,
    size: windows.DWORD,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn ReadFile(
    handle: windows.HANDLE,
    buffer: [*]u8,
    bytes_to_read: windows.DWORD,
    bytes_read: *windows.DWORD,
    overlapped: ?*anyopaque,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn WriteFile(
    handle: windows.HANDLE,
    buffer: [*]const u8,
    bytes_to_write: windows.DWORD,
    bytes_written: *windows.DWORD,
    overlapped: ?*anyopaque,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn CreatePseudoConsole(
    size: Coord,
    input: windows.HANDLE,
    output: windows.HANDLE,
    flags: windows.DWORD,
    pseudoconsole: *windows.HANDLE,
) callconv(.winapi) i32;

extern "kernel32" fn ClosePseudoConsole(pseudoconsole: windows.HANDLE) callconv(.winapi) void;

extern "kernel32" fn InitializeProcThreadAttributeList(
    attribute_list: ?*anyopaque,
    attribute_count: windows.DWORD,
    flags: windows.DWORD,
    bytes: *usize,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn UpdateProcThreadAttribute(
    attribute_list: *anyopaque,
    flags: windows.DWORD,
    attribute: usize,
    value: *anyopaque,
    value_bytes: usize,
    previous_value: ?*anyopaque,
    return_bytes: ?*usize,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn DeleteProcThreadAttributeList(attribute_list: *anyopaque) callconv(.winapi) void;

extern "kernel32" fn WaitForSingleObject(
    handle: windows.HANDLE,
    milliseconds: windows.DWORD,
) callconv(.winapi) windows.DWORD;

extern "kernel32" fn GetExitCodeProcess(
    process: windows.HANDLE,
    exit_code: *windows.DWORD,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn GetFileAttributesW(path: [*:0]const u16) callconv(.winapi) windows.DWORD;
extern "kernel32" fn CreateEventW(
    attributes: ?*windows.SECURITY_ATTRIBUTES,
    manual_reset: windows.BOOL,
    initial_state: windows.BOOL,
    name: ?[*:0]const u16,
) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn SetEvent(event: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn Sleep(milliseconds: windows.DWORD) callconv(.winapi) void;

fn ByteSpsc(comptime capacity: usize) type {
    comptime {
        if (capacity == 0 or (capacity & (capacity - 1)) != 0)
            @compileError("ByteSpsc capacity must be a power of two");
    }
    return struct {
        const Self = @This();
        const mask = capacity - 1;

        head: std.atomic.Value(usize) = .init(0),
        tail: std.atomic.Value(usize) = .init(0),
        bytes: [capacity]u8 = undefined,

        fn count(self: *const Self) usize {
            return self.tail.load(.acquire) -% self.head.load(.acquire);
        }

        /// Copies one bounded producer chunk and publishes it with one release
        /// store. Returning zero is the normal full-ring result.
        fn push(self: *Self, source: []const u8) usize {
            const tail = self.tail.load(.monotonic);
            const used = tail -% self.head.load(.acquire);
            const n = @min(source.len, capacity - used);
            if (n == 0) return 0;
            const start = tail & mask;
            const first = @min(n, capacity - start);
            @memcpy(self.bytes[start .. start + first], source[0..first]);
            if (first < n) @memcpy(self.bytes[0 .. n - first], source[first..n]);
            self.tail.store(tail +% n, .release);
            return n;
        }

        /// Copies one bounded consumer chunk and frees it with one release
        /// store. Returning zero is the normal empty-ring result.
        fn pop(self: *Self, destination: []u8) usize {
            const head = self.head.load(.monotonic);
            const available = self.tail.load(.acquire) -% head;
            const n = @min(destination.len, available);
            if (n == 0) return 0;
            const start = head & mask;
            const first = @min(n, capacity - start);
            @memcpy(destination[0..first], self.bytes[start .. start + first]);
            if (first < n) @memcpy(destination[first..n], self.bytes[0 .. n - first]);
            self.head.store(head +% n, .release);
            return n;
        }
    };
}

const Shell = enum { powershell, cmd };

/// Builds only the command text. Shell discovery and the absolute executable
/// path stay in `PreparedCommand`, which keeps this parser testable on Linux.
fn buildCommandText(request: terminal.SpawnRequest, shell: Shell, output: []u8) ![]const u8 {
    if (request.command.len > max_command_bytes) return Error.CommandTooLarge;
    if (std.mem.indexOfScalar(u8, request.command, 0) != null) return Error.InvalidCommand;
    if (request.command.len != 0 and !std.unicode.utf8ValidateSlice(request.command)) return Error.InvalidCommand;

    if (request.shell_command) {
        if (std.mem.trim(u8, request.command, " \t\r\n").len == 0) return Error.InvalidCommand;
        return switch (shell) {
            .powershell => encodePowerShellCommand(request.command, output),
            .cmd => std.fmt.bufPrint(
                output,
                "cmd.exe /d /s /c \"{s}\"",
                .{request.command},
            ) catch Error.CommandTooLarge,
        };
    }

    if (request.command.len != 0) {
        if (std.mem.trim(u8, request.command, " \t\r\n").len == 0) return Error.InvalidCommand;
        if (request.command.len > output.len) return Error.CommandTooLarge;
        @memcpy(output[0..request.command.len], request.command);
        return output[0..request.command.len];
    }
    return switch (shell) {
        .powershell => "powershell.exe -NoLogo",
        .cmd => "cmd.exe /d /q",
    };
}

/// PowerShell's `-Command` reparses the Windows command line, so quotes and
/// trailing backslashes in an arbitrary editor command cannot round-trip as
/// plain argv text. `-EncodedCommand` accepts base64 UTF-16LE and preserves the
/// requested command byte-for-codepoint without an additional quoting layer.
fn encodePowerShellCommand(command: []const u8, output: []u8) ![]const u8 {
    const prefix = "powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand ";
    var utf16: [max_command_bytes]u16 = undefined;
    const unit_count = std.unicode.utf8ToUtf16Le(&utf16, command) catch return Error.InvalidCommand;
    const command_bytes = std.mem.sliceAsBytes(utf16[0..unit_count]);
    const encoded_len = std.base64.standard.Encoder.calcSize(command_bytes.len);
    if (prefix.len + encoded_len > output.len) return Error.CommandTooLarge;
    @memcpy(output[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(output[prefix.len .. prefix.len + encoded_len], command_bytes);
    return output[0 .. prefix.len + encoded_len];
}

const PreparedCommand = struct {
    application: [768]u16 = undefined,
    application_len: usize = 0,
    command_line: [max_command_text_bytes + 1]u16 = undefined,
    command_line_len: usize = 0,

    fn init(request: terminal.SpawnRequest) !PreparedCommand {
        var self: PreparedCommand = .{};
        var command_utf8: [max_command_text_bytes]u8 = undefined;
        var shell: Shell = .powershell;

        if (request.command.len == 0 or request.shell_command) {
            if (!self.setSystemApplication("\\WindowsPowerShell\\v1.0\\powershell.exe")) {
                shell = .cmd;
                if (!self.setSystemApplication("\\cmd.exe")) return Error.ProcessUnavailable;
            }
        }

        const text = try buildCommandText(request, shell, &command_utf8);
        self.command_line_len = std.unicode.utf8ToUtf16Le(
            self.command_line[0 .. self.command_line.len - 1],
            text,
        ) catch return Error.InvalidCommand;
        self.command_line[self.command_line_len] = 0;
        return self;
    }

    fn setSystemApplication(self: *PreparedCommand, suffix_utf8: []const u8) bool {
        const system = windows.getSystemDirectoryWtf16Le();
        if (system.len >= self.application.len) return false;
        @memcpy(self.application[0..system.len], system);
        const suffix_len = std.unicode.utf8ToUtf16Le(
            self.application[system.len .. self.application.len - 1],
            suffix_utf8,
        ) catch return false;
        self.application_len = system.len + suffix_len;
        self.application[self.application_len] = 0;
        const attributes = GetFileAttributesW(self.applicationPtr().?);
        return attributes != windows.INVALID_FILE_ATTRIBUTES and
            (attributes & file_attribute_directory) == 0;
    }

    fn applicationPtr(self: *const PreparedCommand) ?[*:0]const u16 {
        if (self.application_len == 0) return null;
        return @ptrCast(&self.application[0]);
    }

    fn commandLinePtr(self: *PreparedCommand) [*:0]u16 {
        return @ptrCast(&self.command_line[0]);
    }
};

const PreparedCwd = struct {
    path: [max_cwd_bytes + 1]u16 = undefined,
    len: usize = 0,

    fn init(cwd: []const u8) !PreparedCwd {
        var self: PreparedCwd = .{};
        if (cwd.len == 0) return self;
        if (cwd.len > max_cwd_bytes) return Error.CwdTooLarge;
        if (std.mem.indexOfScalar(u8, cwd, 0) != null) return Error.InvalidCwd;
        self.len = std.unicode.utf8ToUtf16Le(self.path[0..max_cwd_bytes], cwd) catch return Error.InvalidCwd;
        self.path[self.len] = 0;
        const attributes = GetFileAttributesW(self.ptr().?);
        if (attributes == windows.INVALID_FILE_ATTRIBUTES or
            (attributes & file_attribute_directory) == 0) return Error.InvalidCwd;
        return self;
    }

    fn ptr(self: *const PreparedCwd) ?[*:0]const u16 {
        if (self.len == 0) return null;
        return @ptrCast(&self.path[0]);
    }
};

const Child = struct {
    hpc: windows.HANDLE,
    process: windows.HANDLE,
    input_write: windows.HANDLE,
    output_read: windows.HANDLE,
    input_event: windows.HANDLE,
    output_space_event: windows.HANDLE,
    input: ByteSpsc(input_capacity) = .{},
    output: ByteSpsc(output_capacity) = .{},
    discard_output: std.atomic.Value(bool) = .init(false),
    process_signaled: std.atomic.Value(bool) = .init(false),
    hpc_closed: std.atomic.Value(bool) = .init(false),
    reader_done: std.atomic.Value(bool) = .init(false),
    writer_done: std.atomic.Value(bool) = .init(false),
    monitor_done: std.atomic.Value(bool) = .init(false),
    exit_code: std.atomic.Value(i32) = .init(255),
    reader_thread: ?std.Thread = null,
    writer_thread: ?std.Thread = null,
    monitor_thread: ?std.Thread = null,
    /// Main-thread-only retirement marker. Natural exit is reported from the
    /// frame callback, but handle joining and heap reclamation wait until the
    /// next explicit spawn or runtime teardown.
    exited_reported: bool = false,

    fn closePseudoConsoleOnce(self: *Child) void {
        if (self.hpc_closed.cmpxchgStrong(false, true, .acq_rel, .acquire) == null)
            ClosePseudoConsole(self.hpc);
    }

    fn finished(self: *const Child) bool {
        return self.reader_done.load(.acquire) and
            self.writer_done.load(.acquire) and
            self.monitor_done.load(.acquire);
    }

    /// Used for explicit tab/runtime teardown and partially-started children.
    /// The reader switches to discard mode before ClosePseudoConsole so its
    /// synchronous output pipe can never fill and deadlock the close call.
    fn shutdownAndJoin(self: *Child) void {
        self.discard_output.store(true, .release);
        _ = SetEvent(self.input_event);
        _ = SetEvent(self.output_space_event);
        self.closePseudoConsoleOnce();

        if (self.monitor_thread) |thread| {
            thread.join();
        } else {
            windows.CloseHandle(self.process);
        }
        if (self.writer_thread) |thread| {
            thread.join();
        } else {
            windows.CloseHandle(self.input_write);
        }
        if (self.reader_thread) |thread| {
            thread.join();
        } else {
            windows.CloseHandle(self.output_read);
        }
        windows.CloseHandle(self.input_event);
        windows.CloseHandle(self.output_space_event);
    }

    /// All three done flags carry release/acquire synchronization, so these
    /// joins cannot wait once a natural exit reaches this path.
    fn joinFinished(self: *Child) void {
        self.monitor_thread.?.join();
        self.writer_thread.?.join();
        self.reader_thread.?.join();
        windows.CloseHandle(self.input_event);
        windows.CloseHandle(self.output_space_event);
    }
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    slots: [max_processes]?*Child = [_]?*Child{null} ** max_processes,
    generations: [max_processes]u32 = [_]u32{0} ** max_processes,

    pub fn init(allocator: std.mem.Allocator) Runtime {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Runtime) void {
        if (builtin.os.tag == .windows) {
            for (self.slots, 0..) |slot, index| if (slot != null) self.closeIndex(index);
        }
        self.* = undefined;
    }

    pub fn adapter(self: *Runtime) terminal.Adapter {
        return .{
            .ctx = self,
            .spawnFn = spawnFn,
            .readFn = readFn,
            .writeFn = writeFn,
            .closeFn = closeFn,
        };
    }

    pub fn asAdapter(self: *Runtime) terminal.Adapter {
        return self.adapter();
    }

    fn nextToken(self: *Runtime, index: usize) terminal.Process {
        self.generations[index] +%= 1;
        if (self.generations[index] == 0) self.generations[index] = 1;
        return (@as(u64, self.generations[index]) << 8) | @as(u64, index + 1);
    }

    fn indexFor(self: *Runtime, process: terminal.Process) ?usize {
        if (process == 0) return null;
        const encoded = process & 0xff;
        if (encoded == 0 or encoded > max_processes) return null;
        const index: usize = @intCast(encoded - 1);
        const child = self.slots[index] orelse return null;
        if (child.exited_reported) return null;
        if ((process >> 8) != self.generations[index]) return null;
        return index;
    }

    fn closeIndex(self: *Runtime, index: usize) void {
        const child = self.slots[index] orelse return;
        if (child.exited_reported)
            child.joinFinished()
        else
            child.shutdownAndJoin();
        self.allocator.destroy(child);
        self.slots[index] = null;
    }

    fn reportExited(self: *Runtime, index: usize) terminal.ReadResult {
        const child = self.slots[index].?;
        const code = child.exit_code.load(.acquire);
        child.exited_reported = true;
        return .{ .exited = code };
    }

    /// Retired children have already stopped every worker. Reap them only on
    /// this explicit user-action path, never from per-frame terminal polling.
    fn reapReported(self: *Runtime) void {
        for (self.slots, 0..) |slot, index| {
            if (slot) |child| if (child.exited_reported) self.closeIndex(index);
        }
    }
};

fn spawnFn(ctx: *anyopaque, request: terminal.SpawnRequest) anyerror!terminal.Process {
    if (builtin.os.tag != .windows) return Error.UnsupportedPlatform;
    const self: *Runtime = @ptrCast(@alignCast(ctx));
    return spawnWindows(self, request);
}

fn readFn(ctx: *anyopaque, process: terminal.Process, destination: []u8) anyerror!terminal.ReadResult {
    if (builtin.os.tag != .windows) return Error.UnsupportedPlatform;
    const self: *Runtime = @ptrCast(@alignCast(ctx));
    const index = self.indexFor(process) orelse return Error.ProcessUnavailable;
    if (destination.len == 0) return .would_block;
    const child = self.slots[index].?;
    const count = child.output.pop(destination[0..@min(destination.len, max_read_bytes)]);
    if (count != 0) {
        _ = SetEvent(child.output_space_event);
        return .{ .bytes = count };
    }
    if (child.finished()) return self.reportExited(index);
    return .would_block;
}

fn writeFn(ctx: *anyopaque, process: terminal.Process, bytes: []const u8) anyerror!terminal.WriteResult {
    if (builtin.os.tag != .windows) return Error.UnsupportedPlatform;
    const self: *Runtime = @ptrCast(@alignCast(ctx));
    const index = self.indexFor(process) orelse return Error.ProcessUnavailable;
    const child = self.slots[index].?;
    if (child.process_signaled.load(.acquire) or child.discard_output.load(.acquire))
        return Error.ProcessExited;
    if (bytes.len == 0) return .{ .written = 0 };
    const count = child.input.push(bytes[0..@min(bytes.len, max_write_bytes)]);
    if (count == 0) return .would_block;
    _ = SetEvent(child.input_event);
    return .{ .written = count };
}

fn closeFn(ctx: *anyopaque, process: terminal.Process) void {
    if (builtin.os.tag != .windows) return;
    const self: *Runtime = @ptrCast(@alignCast(ctx));
    const index = self.indexFor(process) orelse return;
    self.closeIndex(index);
}

fn spawnWindows(self: *Runtime, request: terminal.SpawnRequest) !terminal.Process {
    self.reapReported();
    var slot_index: ?usize = null;
    for (self.slots, 0..) |slot, index| if (slot == null) {
        slot_index = index;
        break;
    };
    const index = slot_index orelse return Error.TooManyProcesses;

    var prepared = try PreparedCommand.init(request);
    var prepared_cwd = try PreparedCwd.init(request.cwd);

    var input_read: ?windows.HANDLE = null;
    var input_write: ?windows.HANDLE = null;
    var output_read: ?windows.HANDLE = null;
    var output_write: ?windows.HANDLE = null;
    var hpc: ?windows.HANDLE = null;
    var process: ?windows.HANDLE = null;
    var input_event: ?windows.HANDLE = null;
    var output_space_event: ?windows.HANDLE = null;
    defer {
        if (output_space_event) |handle| windows.CloseHandle(handle);
        if (input_event) |handle| windows.CloseHandle(handle);
        if (process) |handle| windows.CloseHandle(handle);
        if (hpc) |handle| ClosePseudoConsole(handle);
        if (output_write) |handle| windows.CloseHandle(handle);
        if (output_read) |handle| windows.CloseHandle(handle);
        if (input_write) |handle| windows.CloseHandle(handle);
        if (input_read) |handle| windows.CloseHandle(handle);
    }

    var raw_input_read: windows.HANDLE = undefined;
    var raw_input_write: windows.HANDLE = undefined;
    if (!CreatePipe(&raw_input_read, &raw_input_write, null, 0).toBool()) return Error.SystemCallFailed;
    input_read = raw_input_read;
    input_write = raw_input_write;

    var raw_output_read: windows.HANDLE = undefined;
    var raw_output_write: windows.HANDLE = undefined;
    if (!CreatePipe(&raw_output_read, &raw_output_write, null, 0).toBool()) return Error.SystemCallFailed;
    output_read = raw_output_read;
    output_write = raw_output_write;

    var raw_hpc: windows.HANDLE = undefined;
    if (CreatePseudoConsole(
        .{ .x = initial_columns, .y = initial_rows },
        input_read.?,
        output_write.?,
        0,
        &raw_hpc,
    ) < 0) return Error.ConPtyUnavailable;
    hpc = raw_hpc;

    var attribute_bytes: usize = 0;
    _ = InitializeProcThreadAttributeList(null, 1, 0, &attribute_bytes);
    if (attribute_bytes == 0) return Error.SystemCallFailed;
    const attribute_storage = try self.allocator.alignedAlloc(u8, .of(usize), attribute_bytes);
    defer self.allocator.free(attribute_storage);
    const attributes: *anyopaque = @ptrCast(attribute_storage.ptr);
    if (!InitializeProcThreadAttributeList(attributes, 1, 0, &attribute_bytes).toBool())
        return Error.SystemCallFailed;
    defer DeleteProcThreadAttributeList(attributes);
    var hpc_attribute = raw_hpc;
    if (!UpdateProcThreadAttribute(
        attributes,
        0,
        proc_thread_attribute_pseudoconsole,
        @ptrCast(&hpc_attribute),
        @sizeOf(windows.HANDLE),
        null,
        null,
    ).toBool()) return Error.SystemCallFailed;

    var startup: StartupInfoExW = std.mem.zeroes(StartupInfoExW);
    startup.startup_info.cb = @sizeOf(StartupInfoExW);
    startup.attribute_list = attributes;
    var process_info: windows.PROCESS.INFORMATION = undefined;
    if (!windows.kernel32.CreateProcessW(
        prepared.applicationPtr(),
        prepared.commandLinePtr(),
        null,
        null,
        .FALSE,
        .{ .extended_startupinfo_present = true },
        null,
        prepared_cwd.ptr(),
        &startup.startup_info,
        &process_info,
    ).toBool()) return Error.SystemCallFailed;
    process = process_info.hProcess;
    windows.CloseHandle(process_info.hThread);

    input_event = CreateEventW(null, .FALSE, .FALSE, null) orelse return Error.SystemCallFailed;
    output_space_event = CreateEventW(null, .FALSE, .FALSE, null) orelse return Error.SystemCallFailed;

    // ConPTY owns references after CreateProcess. Dropping the host's copies
    // is required for EOF/broken-pipe detection during natural child exit.
    windows.CloseHandle(input_read.?);
    input_read = null;
    windows.CloseHandle(output_write.?);
    output_write = null;

    const child = try self.allocator.create(Child);
    child.* = .{
        .hpc = hpc.?,
        .process = process.?,
        .input_write = input_write.?,
        .output_read = output_read.?,
        .input_event = input_event.?,
        .output_space_event = output_space_event.?,
    };
    hpc = null;
    process = null;
    input_write = null;
    output_read = null;
    input_event = null;
    output_space_event = null;
    errdefer {
        child.shutdownAndJoin();
        self.allocator.destroy(child);
    }

    child.reader_thread = try std.Thread.spawn(.{}, readerMain, .{child});
    child.writer_thread = try std.Thread.spawn(.{}, writerMain, .{child});
    child.monitor_thread = try std.Thread.spawn(.{}, monitorMain, .{child});

    self.slots[index] = child;
    return self.nextToken(index);
}

fn readerMain(child: *Child) void {
    defer {
        windows.CloseHandle(child.output_read);
        child.reader_done.store(true, .release);
    }
    var buffer: [max_read_bytes]u8 = undefined;
    while (true) {
        var read_count: windows.DWORD = 0;
        if (!ReadFile(child.output_read, &buffer, buffer.len, &read_count, null).toBool()) break;
        if (read_count == 0) break;

        const bytes = buffer[0..read_count];
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (child.discard_output.load(.acquire)) break;
            const copied = child.output.push(bytes[offset..]);
            offset += copied;
            if (copied != 0) continue;
            // After the root process exits, preserve everything that still
            // fits but never let an inactive terminal's full ring deadlock
            // ClosePseudoConsole's final output flush.
            if (child.process_signaled.load(.acquire)) break;
            _ = WaitForSingleObject(child.output_space_event, wait_infinite);
        }
    }
}

fn writerMain(child: *Child) void {
    defer {
        windows.CloseHandle(child.input_write);
        child.writer_done.store(true, .release);
    }
    var buffer: [max_write_bytes]u8 = undefined;
    outer: while (!child.discard_output.load(.acquire) and
        !child.process_signaled.load(.acquire))
    {
        const count = child.input.pop(&buffer);
        if (count == 0) {
            _ = WaitForSingleObject(child.input_event, wait_infinite);
            continue;
        }
        var offset: usize = 0;
        while (offset < count) {
            if (child.discard_output.load(.acquire) or child.process_signaled.load(.acquire))
                break :outer;
            var written: windows.DWORD = 0;
            if (!WriteFile(
                child.input_write,
                buffer[offset..count].ptr,
                @intCast(count - offset),
                &written,
                null,
            ).toBool() or written == 0) break :outer;
            offset += written;
        }
    }
}

fn monitorMain(child: *Child) void {
    defer child.monitor_done.store(true, .release);
    _ = WaitForSingleObject(child.process, wait_infinite);
    var raw_exit_code: windows.DWORD = 255;
    _ = GetExitCodeProcess(child.process, &raw_exit_code);
    child.exit_code.store(@bitCast(raw_exit_code), .release);
    child.process_signaled.store(true, .release);
    _ = SetEvent(child.input_event);
    _ = SetEvent(child.output_space_event);
    // This worker may block while ConPTY emits its final frame. The dedicated
    // reader remains alive and drains/discards it concurrently.
    child.closePseudoConsoleOnce();
    windows.CloseHandle(child.process);
}

test "Windows command lines distinguish interactive and one-shot shells" {
    var buffer: [max_command_text_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(
        "powershell.exe -NoLogo",
        try buildCommandText(.{}, .powershell, &buffer),
    );
    const original_command = "Write-Output '\u{96ea} \"quoted\" C:\\tail\\'";
    const powershell_prefix = "powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand ";
    const powershell = try buildCommandText(
        .{ .command = original_command, .shell_command = true },
        .powershell,
        &buffer,
    );
    try std.testing.expect(std.mem.startsWith(u8, powershell, powershell_prefix));
    const encoded = powershell[powershell_prefix.len..];
    var decoded_storage: [128]u8 = undefined;
    const decoded = decoded_storage[0..try std.base64.standard.Decoder.calcSizeForSlice(encoded)];
    try std.base64.standard.Decoder.decode(decoded, encoded);
    var expected_utf16: [64]u16 = undefined;
    const expected_units = try std.unicode.utf8ToUtf16Le(&expected_utf16, original_command);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(expected_utf16[0..expected_units]), decoded);
    try std.testing.expectEqualStrings(
        "cmd.exe /d /s /c \"echo hi\"",
        try buildCommandText(.{ .command = "echo hi", .shell_command = true }, .cmd, &buffer),
    );
    try std.testing.expectEqualStrings(
        "\"C:\\Program Files\\bb.exe\" repl",
        try buildCommandText(.{ .command = "\"C:\\Program Files\\bb.exe\" repl" }, .cmd, &buffer),
    );
    try std.testing.expectError(Error.InvalidCommand, buildCommandText(.{ .command = "   " }, .cmd, &buffer));
}

test "Windows terminal byte rings preserve wraparound and bounded backpressure" {
    var ring: ByteSpsc(8) = .{};
    try std.testing.expectEqual(@as(usize, 6), ring.push("abcdef"));
    var first: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), ring.pop(&first));
    try std.testing.expectEqualStrings("abcd", &first);
    try std.testing.expectEqual(@as(usize, 5), ring.push("ghijk"));
    try std.testing.expectEqual(@as(usize, 1), ring.push("z"));
    try std.testing.expectEqual(@as(usize, 0), ring.push("q"));
    var second: [8]u8 = undefined;
    const count = ring.pop(&second);
    try std.testing.expectEqualStrings("efghijkz", second[0..count]);
    try std.testing.expectEqual(@as(usize, 0), ring.count());
}

test "non-Windows ConPTY adapter reports the platform boundary" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var runtime = Runtime.init(std.testing.allocator);
    defer runtime.deinit();
    const adapter = runtime.adapter();
    try std.testing.expectError(Error.UnsupportedPlatform, adapter.spawnFn(adapter.ctx, .{}));
}

test "Windows ConPTY transports output and reports child exit" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var runtime = Runtime.init(std.testing.allocator);
    defer runtime.deinit();
    const adapter = runtime.adapter();
    const process = try adapter.spawnFn(adapter.ctx, .{
        .command = "echo NITRO_CONPTY_OK",
        .shell_command = true,
    });
    defer adapter.closeFn(adapter.ctx, process);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    var exit_code: ?i32 = null;
    var buffer: [max_read_bytes]u8 = undefined;
    var attempts: usize = 0;
    while (attempts < 5000 and exit_code == null) : (attempts += 1) {
        switch (try adapter.readFn(adapter.ctx, process, &buffer)) {
            .would_block => Sleep(1),
            .bytes => |count| try output.appendSlice(std.testing.allocator, buffer[0..count]),
            .exited => |code| exit_code = code,
        }
    }
    try std.testing.expectEqual(@as(?i32, 0), exit_code);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "NITRO_CONPTY_OK") != null);
}
