//! lsp — LSP client machinery (Phase 3): JSON-RPC 2.0 framing over stdio,
//! a worker-threaded client with SPSC-ring handoff and generation counters,
//! and UTF-16 position mapping against the document mirror the editor fills
//! from a rope snapshot. Editor/tree-sitter integration lands separately.

const std = @import("std");

pub const client = @import("client.zig");
pub const lifecycle = @import("lifecycle.zig");
pub const jsonrpc = @import("jsonrpc.zig");
pub const position = @import("position.zig");
pub const protocol = @import("protocol.zig");

test {
    _ = client;
    _ = lifecycle;
    _ = jsonrpc;
    _ = position;
    _ = protocol;
    std.testing.refAllDecls(client);
    std.testing.refAllDecls(jsonrpc);
    std.testing.refAllDecls(position);
    std.testing.refAllDecls(protocol);
}
