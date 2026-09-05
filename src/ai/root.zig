//! ai — the editor↔sidecar protocol (Core Decision #9), comptime-shared.
//!
//! This module is the single definition of the AI wire format. It is imported
//! by the editor tree (through `src/tests.zig` and, later, the staged-edit
//! machinery) and by the sidecar binary as the `ai` module (`build.zig`
//! `addImport("ai", ...)` points at this same source file). Duplicating any
//! of it on either side is a bug.
//!
//! Deliberately free of C, `std.http`, and any dependency on
//! `src/{editor,gpu,platform,lsp}`: the editor links this in, and risk #10
//! keeps `std.http` in the sidecar binary only.
//!
//! - `jsonlines`: `\n`-delimited byte framing (the `src/lsp/jsonrpc.zig`
//!   role for this transport).
//! - `protocol`: versioned message shapes plus encode/decode for both
//!   directions.

pub const jsonlines = @import("jsonlines.zig");
pub const protocol = @import("protocol.zig");

pub const schema_version = protocol.schema_version;
pub const ClientMessage = protocol.ClientMessage;
pub const ServerMessage = protocol.ServerMessage;
pub const Provider = protocol.Provider;
pub const ErrorCode = protocol.ErrorCode;
pub const FinishReason = protocol.FinishReason;

test {
    _ = jsonlines;
    _ = protocol;
}
