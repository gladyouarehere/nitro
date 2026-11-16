//! Root test aggregator: imports every src/ module so all their unit tests
//! land in one test binary. Phase 1+ adds real tests inside the modules.

test {
    _ = @import("main.zig");
    _ = @import("core/root.zig");
    _ = @import("platform/root.zig");
    _ = @import("framework/root.zig");
    _ = @import("buffer/root.zig");
    _ = @import("gpu/root.zig");
    _ = @import("text/root.zig");
    _ = @import("ui/root.zig");
    _ = @import("editor/root.zig");
    _ = @import("editor/lsp_completion.zig");
    _ = @import("editor/python_modules.zig");
    _ = @import("editor/go_tools.zig");
    _ = @import("editor/grammar_tools.zig");
    _ = @import("editor/language_support.zig");
    _ = @import("lsp/root.zig");
    _ = @import("ai/root.zig");
    _ = @import("ai/client.zig");
    _ = @import("scheme/root.zig");
    _ = @import("clojure/root.zig");
    _ = @import("reverse/root.zig");
}
