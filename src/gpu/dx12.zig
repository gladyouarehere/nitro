//! gpu/dx12 — Windows D3D12 backend seam stub (decision #3 renderer seam).
//!
//! TEMPORARY SCAFFOLDING for the wave-2 Windows port: this stub presents the
//! exact public surface of vulkan.Renderer so src/gpu/root.zig can seam to it
//! at comptime and the Windows target compiles end-to-end. The real D3D12
//! implementation (swapchain, analytic Bezier text pipelines, device-loss
//! recovery) lands in wave 3; init() therefore fails honestly instead of
//! pretending to render.

const std = @import("std");
const batcher = @import("../ui/batcher.zig");
const mesh_mod = @import("../ui/mesh.zig");
const outline = @import("../text/outline.zig");

pub const types = @import("types.zig");

// Shared seam types (identical public API to vulkan.zig — see root.zig).
pub const OutputEncoding = types.OutputEncoding;
pub const HdrRequest = types.HdrRequest;
pub const FrameStats = types.FrameStats;
pub const Options = types.Options;
pub const Scene = types.Scene;
pub const OutputStats = types.OutputStats;
pub const SceneStats = types.SceneStats;
pub const BindlessStats = types.BindlessStats;
pub const AnalyticStats = types.AnalyticStats;
pub const scrgb_reference_nits = types.scrgb_reference_nits;
pub const default_sdr_white_nits = types.default_sdr_white_nits;
pub const default_text_sharpen = types.default_text_sharpen;
pub const monotonicNowNs = types.monotonicNowNs;

pub const Renderer = struct {
    /// Completed device-loss recoveries this session (API parity with
    /// vulkan.Renderer; surfaced by the run loop as `device_lost_recoveries`).
    device_lost_recoveries: u64 = 0,
    /// Returns error.D3D12Unavailable until wave 3 delivers the real D3D12
    /// backend (see the module doc comment).
    pub fn init(
        allocator: std.mem.Allocator,
        sdl_window: *anyopaque,
        options: Options,
    ) !Renderer {
        _ = allocator;
        _ = sdl_window;
        _ = options;
        return error.D3D12Unavailable;
    }

    /// No renderer can exist while init fails, so deinit never runs; kept for
    /// API parity with vulkan.Renderer.
    pub fn deinit(self: *Renderer) void {
        _ = self;
    }

    pub fn stats(self: *const Renderer) FrameStats {
        _ = self;
        return .{ .acquire_wait_ns = 0, .submit_ns = 0, .submit_end_ns = 0 };
    }

    pub fn outputStats(self: *const Renderer) OutputStats {
        _ = self;
        return .{
            .format = 0,
            .color_space = 0,
            .hdr = false,
            .encoding = .passthrough,
            .luminance_scale = 1.0,
            .sdr_white_nits = 0,
            .metadata_set = false,
            .colorspace_ext = false,
            .metadata_ext = false,
        };
    }

    pub fn bindlessStats(self: *const Renderer) BindlessStats {
        _ = self;
        return .{
            .descriptor_sets = 0,
            .push_constant_bytes = 0,
            .resources_resolved = 0,
            .resources_total = 0,
        };
    }

    pub fn analyticStats(self: *const Renderer) AnalyticStats {
        _ = self;
        return .{
            .compute_ns = 0,
            .graphics_ns = 0,
            .overlap_ns = 0,
            .overlap_frames = 0,
            .samples = 0,
            .independent_queue = false,
        };
    }

    pub fn recreate(self: *Renderer) error{ D3D12Unavailable, DeviceLost }!void {
        _ = self;
        return error.D3D12Unavailable;
    }

    pub fn uploadOutlines(self: *Renderer, curves: []const outline.Curve) !void {
        _ = self;
        _ = curves;
        return error.D3D12Unavailable;
    }

    pub fn uploadMesh(
        self: *Renderer,
        vertices: []const mesh_mod.Vertex,
        indices: []const u32,
    ) !void {
        _ = self;
        _ = vertices;
        _ = indices;
        return error.D3D12Unavailable;
    }

    pub fn captureFrame(self: *Renderer, allocator: std.mem.Allocator) ![]u8 {
        _ = self;
        _ = allocator;
        return error.D3D12Unavailable;
    }

    pub fn captureExtent(self: *const Renderer) [2]u32 {
        _ = self;
        return .{ 0, 0 };
    }

    pub fn sceneStats(self: *const Renderer) SceneStats {
        _ = self;
        return .{ .samples_passed = 0, .frames = 0, .precise = false };
    }

    /// The negotiated depth format, or 0 when the 3D pass is off.
    pub fn depthFormat(self: *const Renderer) u32 {
        _ = self;
        return 0;
    }

    pub fn draw(self: *Renderer, batch: batcher.Batch, clear: [4]f32) error{ D3D12Unavailable, DeviceLost }!void {
        _ = self;
        _ = batch;
        _ = clear;
        return error.D3D12Unavailable;
    }

    pub fn drawScene(
        self: *Renderer,
        scene: ?Scene,
        batch: batcher.Batch,
        clear: [4]f32,
    ) error{ D3D12Unavailable, DeviceLost }!void {
        _ = self;
        _ = scene;
        _ = batch;
        _ = clear;
        return error.D3D12Unavailable;
    }
};