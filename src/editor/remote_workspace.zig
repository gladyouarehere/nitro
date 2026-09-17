//! Headless SSH/Docker workspace model.
//!
//! This module owns only validated connection metadata and bounded messages. It
//! deliberately does not spawn processes or perform network IO: a worker adapter
//! pops requests, executes them, and pushes responses from its own thread.

const std = @import("std");
const spsc = @import("../core/spsc.zig");

const Allocator = std.mem.Allocator;

pub const request_capacity: usize = 16;
pub const response_capacity: usize = 16;
pub const history_capacity: usize = 32;
pub const max_request_path: usize = 1024;
pub const max_response_message: usize = 256;

pub const ParseError = error{
    EmptyTarget,
    InvalidScheme,
    MissingHost,
    InvalidHost,
    InvalidUser,
    InvalidPort,
    InvalidPath,
    InvalidContainer,
    CredentialsNotAllowed,
    PathTraversal,
};

pub const WorkspaceError = ParseError || error{
    WrongState,
    QueueFull,
    RequestTooLarge,
    NoCommand,
    StaleResponse,
    InvalidResponse,
    NoHistory,
};

pub const Kind = enum { ssh, docker };

pub const Lifecycle = enum {
    disconnected,
    connecting,
    connected,
    disconnecting,
    failed,
};

pub const RequestKind = enum {
    connect,
    disconnect,
    reopen,
    read,
    write,
    mkdir,
};

pub const ResponseKind = enum {
    connected,
    disconnected,
    completed,
    failed,
};

/// SSH metadata contains no password, token, or private-key material. Password
/// authorities are rejected by `parseTarget` instead of being retained.
pub const SshTarget = struct {
    user: ?[]u8 = null,
    host: []u8,
    port: u16 = 22,
    remote_root: []u8,

    pub fn deinit(self: *SshTarget, allocator: Allocator) void {
        if (self.user) |value| allocator.free(value);
        allocator.free(self.host);
        allocator.free(self.remote_root);
        self.* = undefined;
    }
};

pub const DockerTarget = struct {
    container: []u8,
    remote_root: []u8,

    pub fn deinit(self: *DockerTarget, allocator: Allocator) void {
        allocator.free(self.container);
        allocator.free(self.remote_root);
        self.* = undefined;
    }
};

pub const Target = union(Kind) {
    ssh: SshTarget,
    docker: DockerTarget,

    pub fn deinit(self: *Target, allocator: Allocator) void {
        switch (self.*) {
            .ssh => |*target| target.deinit(allocator),
            .docker => |*target| target.deinit(allocator),
        }
        self.* = undefined;
    }

    pub fn kind(self: *const Target) Kind {
        return std.meta.activeTag(self.*);
    }

    pub fn remoteRoot(self: *const Target) []const u8 {
        return switch (self.*) {
            .ssh => |target| target.remote_root,
            .docker => |target| target.remote_root,
        };
    }
};
pub const WorkspaceTarget = Target;
pub const ConnectionState = Lifecycle;

fn hasControlByte(text: []const u8) bool {
    for (text) |byte| if (byte < 0x20 or byte == 0x7f) return true;
    return false;
}

fn hasControlOrSpace(text: []const u8) bool {
    for (text) |byte| if (byte == ' ' or byte < 0x20 or byte == 0x7f) return true;
    return false;
}

fn validUser(user: []const u8) bool {
    if (user.len == 0 or user.len > 64) return false;
    for (user) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') return false;
    }
    return true;
}

fn validHost(host: []const u8) bool {
    if (host.len == 0 or host.len > 255 or hasControlOrSpace(host)) return false;
    if (std.mem.indexOfScalar(u8, host, '/') != null) return false;
    if (std.mem.indexOfScalar(u8, host, '\\') != null) return false;
    if (std.mem.indexOfScalar(u8, host, '@') != null) return false;
    if (std.mem.eql(u8, host, ".") or std.mem.eql(u8, host, "..")) return false;
    return true;
}

fn validContainer(container: []const u8) bool {
    if (container.len == 0 or container.len > 128 or hasControlOrSpace(container)) return false;
    if (std.mem.indexOfScalar(u8, container, '/') != null) return false;
    if (std.mem.indexOfScalar(u8, container, '\\') != null) return false;
    if (std.mem.indexOfScalar(u8, container, ':') != null) return false;
    return true;
}

fn validatePath(path: []const u8) ParseError!void {
    if (path.len == 0 or path[0] != '/' or hasControlByte(path)) return error.InvalidPath;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.PathTraversal;
    }
}

fn dupPath(allocator: Allocator, path: []const u8) ![]u8 {
    try validatePath(path);
    return allocator.dupe(u8, path);
}

fn makeSshTarget(
    allocator: Allocator,
    user_text: ?[]const u8,
    host: []const u8,
    port: u16,
    root: []const u8,
) !Target {
    var user: ?[]u8 = null;
    errdefer if (user) |value| allocator.free(value);
    if (user_text) |text| user = try allocator.dupe(u8, text);

    const host_copy = try allocator.dupe(u8, host);
    errdefer allocator.free(host_copy);
    const root_copy = try allocator.dupe(u8, root);
    errdefer allocator.free(root_copy);
    return .{ .ssh = .{
        .user = user,
        .host = host_copy,
        .port = port,
        .remote_root = root_copy,
    } };
}

/// Parse `ssh://[user@]host[:port]/absolute/path` or
/// `docker://container/absolute/path`. Target bytes are passed unchanged.
pub fn parseTarget(allocator: Allocator, text: []const u8) !Target {
    if (text.len == 0) return error.EmptyTarget;
    const prefix = if (std.mem.startsWith(u8, text, "ssh://")) "ssh://" else if (std.mem.startsWith(u8, text, "docker://")) "docker://" else return error.InvalidScheme;
    const body = text[prefix.len..];
    if (body.len == 0) return error.MissingHost;
    const slash = std.mem.indexOfScalar(u8, body, '/') orelse return error.InvalidPath;
    const authority = body[0..slash];
    const root = body[slash..];
    try validatePath(root);
    if (std.mem.indexOfScalar(u8, authority, '?') != null or std.mem.indexOfScalar(u8, authority, '#') != null)
        return error.InvalidPath;

    if (std.mem.eql(u8, prefix, "docker://")) {
        if (!validContainer(authority)) return error.InvalidContainer;
        const container_copy = try allocator.dupe(u8, authority);
        errdefer allocator.free(container_copy);
        const root_copy = try allocator.dupe(u8, root);
        errdefer allocator.free(root_copy);
        return .{ .docker = .{
            .container = container_copy,
            .remote_root = root_copy,
        } };
    }

    var user_text: ?[]const u8 = null;
    var host_port = authority;
    if (std.mem.indexOfScalar(u8, authority, '@')) |at| {
        if (std.mem.indexOfScalarPos(u8, authority, at + 1, '@') != null) return error.InvalidUser;
        const candidate = authority[0..at];
        if (!validUser(candidate)) {
            if (std.mem.indexOfScalar(u8, candidate, ':') != null) return error.CredentialsNotAllowed;
            return error.InvalidUser;
        }
        user_text = candidate;
        host_port = authority[at + 1 ..];
    }
    if (std.mem.indexOfScalar(u8, host_port, ':')) |colon| {
        // Bracketed IPv6 is accepted, while an unbracketed colon is not.
        if (colon == 0 or host_port[0] != '[') {
            if (std.mem.indexOfScalarPos(u8, host_port, colon + 1, ':') != null) return error.InvalidHost;
            const port_text = host_port[colon + 1 ..];
            if (port_text.len == 0) return error.InvalidPort;
            const port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidPort;
            if (port == 0) return error.InvalidPort;
            host_port = host_port[0..colon];
            if (!validHost(host_port)) return error.InvalidHost;
            return makeSshTarget(allocator, user_text, host_port, port, root);
        }
        if (std.mem.indexOfScalar(u8, host_port, ']')) |close| {
            if (close + 1 >= host_port.len or host_port[close + 1] != ':') return error.InvalidPort;
            const port_text = host_port[close + 2 ..];
            const port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidPort;
            if (port == 0) return error.InvalidPort;
            const host = host_port[1..close];
            if (!validHost(host)) return error.InvalidHost;
            return makeSshTarget(allocator, user_text, host, port, root);
        }
        return error.InvalidHost;
    }
    if (!validHost(host_port)) return error.InvalidHost;
    return makeSshTarget(allocator, user_text, host_port, 22, root);
}

pub const PathMapper = struct {
    allocator: Allocator,
    local_root: []u8,
    remote_root: []u8,

    pub fn init(allocator: Allocator, local_root: []const u8, remote_root: []const u8) !PathMapper {
        if (local_root.len == 0 or local_root[0] != '/') return error.InvalidPath;
        try validatePath(remote_root);
        const local_copy = try allocator.dupe(u8, local_root);
        errdefer allocator.free(local_copy);
        const remote_copy = try allocator.dupe(u8, remote_root);
        return .{
            .allocator = allocator,
            .local_root = local_copy,
            .remote_root = remote_copy,
        };
    }

    pub fn deinit(self: *PathMapper) void {
        self.allocator.free(self.local_root);
        self.allocator.free(self.remote_root);
        self.* = undefined;
    }

    fn relative(self: *const PathMapper, path: []const u8, root: []const u8) ![]const u8 {
        _ = self;
        if (!std.mem.startsWith(u8, path, root)) return error.InvalidPath;
        if (root.len != 1 and path.len != root.len and path[root.len] != '/') return error.InvalidPath;
        if (hasControlByte(path)) return error.InvalidPath;
        const rel = path[root.len..];
        var it = std.mem.splitScalar(u8, rel, '/');
        while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return error.PathTraversal;
        return rel;
    }

    pub fn toRemote(self: *const PathMapper, local_path: []const u8) ![]u8 {
        const rel = try self.relative(local_path, self.local_root);
        if (rel.len == 0) return self.allocator.dupe(u8, self.remote_root);
        if (std.mem.endsWith(u8, self.remote_root, "/"))
            return std.mem.concat(self.allocator, u8, &.{ self.remote_root, rel[1..] });
        return std.mem.concat(self.allocator, u8, &.{ self.remote_root, rel });
    }

    pub fn toLocal(self: *const PathMapper, remote_path: []const u8) ![]u8 {
        const rel = try self.relative(remote_path, self.remote_root);
        if (rel.len == 0) return self.allocator.dupe(u8, self.local_root);
        if (std.mem.endsWith(u8, self.local_root, "/"))
            return std.mem.concat(self.allocator, u8, &.{ self.local_root, rel[1..] });
        return std.mem.concat(self.allocator, u8, &.{ self.local_root, rel });
    }
};

pub const Request = struct {
    id: u64,
    kind: RequestKind,
    path: [max_request_path]u8 = undefined,
    path_len: u16 = 0,

    pub fn pathSlice(self: *const Request) []const u8 {
        return self.path[0..self.path_len];
    }
};

pub const Response = struct {
    id: u64,
    kind: ResponseKind,
    message: [max_response_message]u8 = undefined,
    message_len: u16 = 0,

    pub fn messageSlice(self: *const Response) []const u8 {
        return self.message[0..self.message_len];
    }

    pub fn failed(id: u64, text: []const u8) Response {
        var result: Response = .{ .id = id, .kind = .failed };
        const n = @min(text.len, max_response_message);
        @memcpy(result.message[0..n], text[0..n]);
        result.message_len = @intCast(n);
        return result;
    }
};

pub const Command = struct {
    allocator: Allocator,
    argv: [][]u8,

    pub fn deinit(self: *Command) void {
        for (self.argv) |item| self.allocator.free(item);
        self.allocator.free(self.argv);
        self.* = undefined;
    }

    pub fn arg(self: *const Command, index: usize) []const u8 {
        return self.argv[index];
    }
};

fn commandFrom(allocator: Allocator, args: []const []const u8) !Command {
    const argv = try allocator.alloc([]u8, args.len);
    var made: usize = 0;
    errdefer {
        for (argv[0..made]) |arg| allocator.free(arg);
        allocator.free(argv);
    }
    for (args) |arg| {
        argv[made] = try allocator.dupe(u8, arg);
        made += 1;
    }
    return .{ .allocator = allocator, .argv = argv };
}

fn destination(target: *const Target, buffer: *[320]u8) ![]const u8 {
    return switch (target.*) {
        .ssh => |ssh| if (ssh.user) |user| std.fmt.bufPrint(buffer, "{s}@{s}", .{ user, ssh.host }) catch error.InvalidHost else ssh.host,
        .docker => error.NoCommand,
    };
}

/// Build an argv vector. Every value is one argv element; this function never
/// produces a shell command or interpolates user-controlled text into a script.
pub fn buildCommand(allocator: Allocator, target: *const Target, request: Request) !Command {
    var port_buf: [8]u8 = undefined;
    var destination_buf: [320]u8 = undefined;
    const path = request.pathSlice();
    if (request.kind == .read or request.kind == .write or request.kind == .mkdir)
        try validatePath(path);
    switch (target.*) {
        .ssh => |ssh| {
            const dest = try destination(target, &destination_buf);
            const port = std.fmt.bufPrint(&port_buf, "{d}", .{ssh.port}) catch unreachable;
            return switch (request.kind) {
                .disconnect => error.NoCommand,
                .connect, .reopen => commandFrom(allocator, &.{ "ssh", "-p", port, dest, "--", "true" }),
                .read => commandFrom(allocator, &.{ "ssh", "-p", port, dest, "--", "cat", path }),
                .write => commandFrom(allocator, &.{ "ssh", "-p", port, dest, "--", "tee", path }),
                .mkdir => commandFrom(allocator, &.{ "ssh", "-p", port, dest, "--", "mkdir", "-p", path }),
            };
        },
        .docker => |docker| {
            return switch (request.kind) {
                .disconnect => commandFrom(allocator, &.{ "docker", "stop", docker.container }),
                .connect, .reopen => commandFrom(allocator, &.{ "docker", "exec", docker.container, "true" }),
                .read => commandFrom(allocator, &.{ "docker", "exec", docker.container, "cat", path }),
                .write => commandFrom(allocator, &.{ "docker", "exec", "-i", docker.container, "tee", path }),
                .mkdir => commandFrom(allocator, &.{ "docker", "exec", docker.container, "mkdir", "-p", path }),
            };
        },
    }
}

pub const Adapter = struct {
    context: *anyopaque,
    wake: ?*const fn (*anyopaque) void = null,
};

const Transition = struct { before: Lifecycle, after: Lifecycle };

pub const Workspace = struct {
    allocator: Allocator,
    target: Target,
    state: Lifecycle = .disconnected,
    next_id: u64 = 1,
    pending_id: ?u64 = null,
    adapter: ?Adapter = null,
    requests: spsc.Spsc(Request, request_capacity) = .{},
    responses: spsc.Spsc(Response, response_capacity) = .{},
    history: [history_capacity]Transition = undefined,
    history_len: usize = 0,
    history_cursor: usize = 0,

    pub fn init(allocator: Allocator, target: Target) Workspace {
        return .{ .allocator = allocator, .target = target };
    }

    pub fn deinit(self: *Workspace) void {
        self.target.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn setAdapter(self: *Workspace, adapter: ?Adapter) void {
        self.adapter = adapter;
    }

    pub fn kind(self: *const Workspace) Kind {
        return self.target.kind();
    }

    pub fn displayName(self: *const Workspace, buffer: []u8) ![]const u8 {
        return switch (self.target) {
            .ssh => |ssh| if (ssh.user) |user|
                std.fmt.bufPrint(buffer, "ssh://{s}@{s}:{d}{s}", .{ user, ssh.host, ssh.port, ssh.remote_root }) catch error.InvalidHost
            else
                std.fmt.bufPrint(buffer, "ssh://{s}:{d}{s}", .{ ssh.host, ssh.port, ssh.remote_root }) catch error.InvalidHost,
            .docker => |docker| std.fmt.bufPrint(buffer, "docker://{s}{s}", .{ docker.container, docker.remote_root }) catch error.InvalidContainer,
        };
    }

    fn record(self: *Workspace, before: Lifecycle, after: Lifecycle) void {
        if (self.history_cursor < self.history_len) self.history_len = self.history_cursor;
        if (self.history_len == history_capacity) {
            std.mem.copyForwards(Transition, self.history[0 .. history_capacity - 1], self.history[1..]);
            self.history_len -= 1;
            self.history_cursor -= 1;
        }
        self.history[self.history_len] = .{ .before = before, .after = after };
        self.history_len += 1;
        self.history_cursor = self.history_len;
    }

    fn enqueue(self: *Workspace, kind_value: RequestKind, path: []const u8) !u64 {
        if (path.len > max_request_path) return error.RequestTooLarge;
        if (kind_value == .read or kind_value == .write or kind_value == .mkdir) try validatePath(path);
        const id = self.next_id;
        self.next_id +%= 1;
        var request: Request = .{ .id = id, .kind = kind_value, .path_len = @intCast(path.len) };
        @memcpy(request.path[0..path.len], path);
        try self.requests.push(request);
        self.pending_id = id;
        if (self.adapter) |adapter| if (adapter.wake) |wake| wake(adapter.context);
        return id;
    }

    pub fn connect(self: *Workspace) !u64 {
        if (self.state != .disconnected) return error.WrongState;
        const before = self.state;
        const id = try self.enqueue(.connect, self.target.remoteRoot());
        self.state = .connecting;
        self.record(before, self.state);
        return id;
    }

    pub fn disconnect(self: *Workspace) !u64 {
        if (self.state != .connected) return error.WrongState;
        const before = self.state;
        const id = try self.enqueue(.disconnect, "");
        self.state = .disconnecting;
        self.record(before, self.state);
        return id;
    }

    pub fn reopen(self: *Workspace) !u64 {
        if (self.state == .connecting or self.state == .disconnecting) return error.WrongState;
        const before = self.state;
        const id = try self.enqueue(.reopen, self.target.remoteRoot());
        self.state = .connecting;
        self.record(before, self.state);
        return id;
    }

    pub fn enqueueOperation(self: *Workspace, kind_value: RequestKind, path: []const u8) !u64 {
        if (kind_value == .connect or kind_value == .disconnect or kind_value == .reopen) return error.InvalidResponse;
        if (self.state != .connected) return error.WrongState;
        return self.enqueue(kind_value, path);
    }

    /// Worker-side request consumer. It is nonblocking and returns null when idle.
    pub fn workerPopRequest(self: *Workspace) ?Request {
        return self.requests.pop();
    }

    /// Worker-side response producer. It is nonblocking and reports a full ring.
    pub fn workerPushResponse(self: *Workspace, response: Response) !void {
        try self.responses.push(response);
    }

    pub fn pollResponse(self: *Workspace) !?Response {
        const response = self.responses.pop() orelse return null;
        if (self.pending_id == null or self.pending_id.? != response.id) return error.StaleResponse;
        self.pending_id = null;
        switch (response.kind) {
            .connected => {
                if (self.state != .connecting) return error.InvalidResponse;
                self.state = .connected;
            },
            .disconnected => {
                if (self.state != .disconnecting) return error.InvalidResponse;
                self.state = .disconnected;
            },
            .completed => {},
            .failed => self.state = .failed,
        }
        return response;
    }

    pub fn undo(self: *Workspace) !void {
        if (self.history_cursor == 0) return error.NoHistory;
        self.history_cursor -= 1;
        self.state = self.history[self.history_cursor].before;
        self.pending_id = null;
    }

    pub fn redo(self: *Workspace) !void {
        if (self.history_cursor >= self.history_len) return error.NoHistory;
        self.state = self.history[self.history_cursor].after;
        self.history_cursor += 1;
        self.pending_id = null;
    }
};

// Focused model tests: no process, socket, or filesystem calls occur.
test "parses SSH and Docker targets without retaining credentials" {
    var ssh = try parseTarget(std.testing.allocator, "ssh://dev@example.org:2222/work/tree");
    defer ssh.deinit(std.testing.allocator);
    try std.testing.expectEqual(Kind.ssh, ssh.kind());
    try std.testing.expectEqualStrings("example.org", ssh.ssh.host);
    try std.testing.expectEqualStrings("dev", ssh.ssh.user.?);
    try std.testing.expectEqual(@as(u16, 2222), ssh.ssh.port);

    var docker = try parseTarget(std.testing.allocator, "docker://nitro-dev/work/tree");
    defer docker.deinit(std.testing.allocator);
    try std.testing.expectEqual(Kind.docker, docker.kind());
    try std.testing.expectError(error.CredentialsNotAllowed, parseTarget(std.testing.allocator, "ssh://u:p@example.org/work"));
}

test "displayName keeps the SSH user when reopening a connection prompt" {
    const target = try parseTarget(std.testing.allocator, "ssh://dev@example.org:2222/work/tree");
    var workspace = Workspace.init(std.testing.allocator, target);
    defer workspace.deinit();
    var buffer: [max_request_path]u8 = undefined;
    try std.testing.expectEqualStrings("ssh://dev@example.org:2222/work/tree", try workspace.displayName(&buffer));
}

test "rejects traversal and malformed targets" {
    try std.testing.expectError(error.PathTraversal, parseTarget(std.testing.allocator, "ssh://host/a/../b"));
    try std.testing.expectError(error.InvalidScheme, parseTarget(std.testing.allocator, "https://host/a"));
    try std.testing.expectError(error.InvalidContainer, parseTarget(std.testing.allocator, "docker://bad:name/a"));
}

test "argv construction keeps hostile paths as one argument" {
    var target = try parseTarget(std.testing.allocator, "docker://dev/work");
    defer target.deinit(std.testing.allocator);
    var request: Request = .{ .id = 1, .kind = .read, .path_len = 14 };
    @memcpy(request.path[0..14], "/work/a;rm -rf");
    var command = try buildCommand(std.testing.allocator, &target, request);
    defer command.deinit();
    try std.testing.expectEqualStrings("docker", command.arg(0));
    try std.testing.expectEqualStrings("/work/a;rm -rf", command.arg(4));
    try std.testing.expectEqual(@as(usize, 5), command.argv.len);
}

test "path mapping preserves roots and blocks escapes" {
    var mapper = try PathMapper.init(std.testing.allocator, "/home/me/project", "/workspace");
    defer mapper.deinit();
    const remote = try mapper.toRemote("/home/me/project/src/main.zig");
    defer std.testing.allocator.free(remote);
    try std.testing.expectEqualStrings("/workspace/src/main.zig", remote);
    try std.testing.expectError(error.InvalidPath, mapper.toRemote("/home/me/projects/no"));
    try std.testing.expectError(error.PathTraversal, mapper.toLocal("/workspace/../etc"));
}

test "lifecycle response and bounded queue" {
    const target = try parseTarget(std.testing.allocator, "ssh://host/work");
    var workspace = Workspace.init(std.testing.allocator, target);
    defer workspace.deinit();
    const id = try workspace.connect();
    try std.testing.expectEqual(Lifecycle.connecting, workspace.state);
    const request = workspace.workerPopRequest().?;
    try std.testing.expectEqual(id, request.id);
    try workspace.workerPushResponse(.{ .id = id, .kind = .connected });
    _ = try workspace.pollResponse();
    try std.testing.expectEqual(Lifecycle.connected, workspace.state);
    _ = try workspace.disconnect();
    try std.testing.expectEqual(Lifecycle.disconnecting, workspace.state);
}

test "connect transitions are undoable and redoable" {
    const target = try parseTarget(std.testing.allocator, "docker://dev/work");
    var workspace = Workspace.init(std.testing.allocator, target);
    defer workspace.deinit();
    _ = try workspace.connect();
    try workspace.undo();
    try std.testing.expectEqual(Lifecycle.disconnected, workspace.state);
    try workspace.redo();
    try std.testing.expectEqual(Lifecycle.connecting, workspace.state);
}
