//! framework — the reusable graphical-application layer.
//!
//! Import this one file to build any Nitro-hosted program: window and input,
//! GPU renderer, quad/text batcher, analytic font, springs, pacing, and the
//! ready-made `App` composition. The editor (`src/editor/`) and the 3D graph
//! view use the same modules.
//!
//! ```zig
//! const nitro = @import("framework/root.zig");
//! var app = try nitro.App.init(allocator, .{ .font_bytes = font, .font_px = 16 });
//! defer app.deinit();
//! while (true) {
//!     const frame = try app.begin();
//!     if (frame.quit) break;
//!     app.batcher.quad(.{ .x = 10, .y = 10, .w = 100, .h = 100 }, .{ 0x7A, 0xB8, 0xF0, 255 });
//!     try app.present(null);
//!     app.window.idle_wait_ms = app.pace();
//! }
//! ```
//!
//! See `src/framework/demo.zig` for a complete program and `EXTENDING.md` for
//! the walkthrough.

const std = @import("std");

pub const platform = @import("../platform/sdl.zig");
pub const Window = platform.Window;
pub const Event = platform.Event;
pub const Point = platform.Point;
pub const MouseButton = platform.MouseButton;
pub const Wheel = platform.Wheel;
pub const KeyEvent = platform.KeyEvent;
pub const Composition = platform.Composition;

pub const gpu = @import("../gpu/root.zig");
pub const Renderer = gpu.Renderer;
pub const RendererOptions = gpu.Options;
pub const Scene = gpu.Scene;
pub const FrameStats = gpu.FrameStats;
pub const OutputStats = gpu.OutputStats;
pub const monotonicNowNs = gpu.monotonicNowNs;

pub const ui = @import("../ui/root.zig");
pub const Batcher = ui.batcher.Batcher;
pub const Rect = ui.batcher.Rect;
pub const Image = ui.batcher.Image;
pub const Mesh = ui.mesh.Mesh;
pub const MeshBuilder = ui.mesh.Builder;
pub const Spring = ui.spring.Spring;
pub const Split = ui.split.Split;
pub const SplitAxis = ui.split.Axis;
pub const anim = ui.anim;

pub const text = @import("../text/root.zig");
pub const Font = text.outline.Font;
pub const Curve = text.outline.Curve;
pub const shape = text.shape;
pub const default_font = @import("../text/default_font.zig");

pub const App = @import("app.zig").App;
pub const AppOptions = @import("app.zig").Options;
pub const Frame = @import("app.zig").Frame;
pub const modes = @import("modes.zig");
pub const pacing = @import("pacing.zig");

test {
    _ = App;
    _ = modes;
    _ = pacing;
    std.testing.refAllDecls(platform);
    std.testing.refAllDecls(@import("app.zig"));
    std.testing.refAllDecls(modes);
    std.testing.refAllDecls(pacing);
}
