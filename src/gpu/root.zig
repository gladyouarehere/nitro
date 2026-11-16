//! gpu — renderer seam (decision #3): comptime backend selection.
//!
//! `backend` is the OS-appropriate renderer module — D3D12 on Windows,
//! Vulkan elsewhere — and every consumer (src/editor/run.zig,
//! src/editor/graph.zig, src/framework/app.zig) imports this file instead of
//! a concrete backend.
//! Both backends present an identical public API: the `Renderer` struct with
//! init/deinit/stats/outputStats/bindlessStats/analyticStats/recreate/
//! uploadOutlines/uploadMesh/armCapture/captureFrame/captureExtent/
//! sceneStats/
//! depthFormat/draw/drawScene, plus the shared value types in types.zig.
//! Backend C types (VkFormat, D3D12 handles) never cross this seam.

const std = @import("std");

pub const types = @import("types.zig");
pub const capture = @import("capture.zig");

pub const backend = if (@import("builtin").os.tag == .windows)
    @import("dx12.zig")
else
    @import("vulkan.zig");

// The seam's public API: whatever the selected backend exports. Shared types
// and constants are re-exported from types.zig directly so the Vulkan
// backend's own re-exports and this seam cannot drift.
pub const Renderer = backend.Renderer;
pub const Options = types.Options;
pub const FrameStats = types.FrameStats;
pub const Scene = types.Scene;
pub const OutputEncoding = types.OutputEncoding;
pub const HdrRequest = types.HdrRequest;
pub const OutputStats = types.OutputStats;
pub const SceneStats = types.SceneStats;
pub const BindlessStats = types.BindlessStats;
pub const AnalyticStats = types.AnalyticStats;
pub const scrgb_reference_nits = types.scrgb_reference_nits;
pub const default_sdr_white_nits = types.default_sdr_white_nits;
pub const default_text_sharpen = types.default_text_sharpen;
pub const monotonicNowNs = types.monotonicNowNs;

test {
    _ = capture;
    std.testing.refAllDecls(types);
    std.testing.refAllDecls(backend);
}
