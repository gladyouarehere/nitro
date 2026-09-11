//! scheme — live Chez Scheme integration (client, protocol).
//!
//! The swank child script (nitro-swank.scm) is embedded through client.zig.
//! This root is editor-tree only: it pulls in ../lsp/client.zig's transport
//! and is deliberately not part of the sidecar-shared module graph.

pub const client = @import("client.zig");
pub const protocol = @import("protocol.zig");

test {
    _ = client;
    _ = protocol;
}
