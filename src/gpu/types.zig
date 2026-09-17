//! gpu/types — shared renderer-seam types (decision #3).
//!
//! These declarations are renderer-backend-agnostic: both the Vulkan backend
//! (src/gpu/vulkan.zig, Linux) and the D3D12 backend (src/gpu/dx12.zig,
//! Windows) present them so `src/gpu/root.zig` can seam between them at
//! comptime. Everything that names a backend C type (VkFormat, VkPipeline…)
//! stays inside the backend that owns it.

const std = @import("std");
const math = @import("../core/math.zig");

/// How linear light reaches the attachment. The fragment shaders always emit
/// linear light; this picks who applies the transfer function, and is passed
/// to both fragment stages as specialization constant 0.
pub const OutputEncoding = enum(u32) {
    /// The attachment encodes for us: an `_SRGB` format applies the sRGB OETF
    /// in hardware, and an scRGB float attachment stores linear light as-is.
    /// Hardware blending therefore happens in linear light — the physically
    /// correct composite for coverage-weighted text and alpha fades.
    passthrough = 0,
    /// Legacy `_UNORM` + SRGB_NONLINEAR attachment: no hardware transfer
    /// function exists, so the fragment shader applies the OETF and blending
    /// happens in encoded space, exactly as it did before HDR support landed.
    srgb_encode = 1,
};

/// What the caller asked for. `on` is a hard requirement so a verification run
/// cannot silently pass in SDR; `auto` takes HDR when the surface offers it.
pub const HdrRequest = enum { off, auto, on };

/// scRGB defines 1.0 as the 80 cd/m² SDR reference white, so an SDR-authored
/// UI reaches `nits` by scaling linear light by nits/80. Values above 1.0 are
/// legal scRGB signal above that reference — this is the HDR headroom.
pub const scrgb_reference_nits: f32 = 80.0;

/// BT.2408 reference level for graphics/UI white in an HDR container.
pub const default_sdr_white_nits: f32 = 203.0;

/// Coverage sharpening default: slight sharpening is empirically the best
/// trade between edge crispness and hinting-style weight loss; exact area
/// undershoots perceived weight on small text.
pub const default_text_sharpen: f32 = 0.4;

/// Latency-overlay feed — honest measurements for the current frame.
pub const FrameStats = struct {
    /// Fence wait + swapchain acquire: the CPU throttle point.
    acquire_wait_ns: u64,
    /// Command recording + queue submit (CPU-side frame cost).
    submit_ns: u64,
    /// Monotonic timestamp sampled immediately after submit succeeds.
    submit_end_ns: u64,
    /// Newest measured submit→display-sync interval, sticky until the next
    /// measurement replaces it (0 = never measured). D3D12: GetFrameStatistics
    /// SyncQPCTime minus the recorded submit_end_ns — both endpoints on the
    /// QPC-derived clock monotonicNowNs produces on Windows. Vulkan leaves 0
    /// until VK_GOOGLE_display_timing feeds the same seam.
    present_sync_ns: u64 = 0,
    /// Cumulative accepted measurements; callers detect freshness by count.
    present_sync_samples: u64 = 0,
    /// Stamps skipped past or rejected by the sanity bound — presents for
    /// which no trustworthy measurement exists.
    present_sync_misses: u64 = 0,
};

/// Renderer configuration chosen by the caller before the device exists.
pub const Options = struct {
    hdr: HdrRequest = .off,
    /// Display level for SDR white in an HDR container (cd/m²). Ignored in
    /// SDR, where the attachment already defines the range.
    sdr_white_nits: f32 = default_sdr_white_nits,
    /// Coverage sharpening for analytic text, in [0,1]. 0 is exact area.
    text_sharpen: f32 = default_text_sharpen,
    /// Allocate depth attachments and build the mesh pipeline. Off by default:
    /// the 2D editor must not pay a screen-sized depth image, a second
    /// pipeline, or a depth clear for a capability it never uses.
    depth: bool = false,
};

/// What the depth-tested pass draws this frame. The mesh itself was uploaded
/// once (`uploadMesh`); only the camera moves, so a scene is 80 bytes.
pub const Scene = struct {
    /// Camera matrix from core/math — reverse-Z, y-down clip space.
    view_projection: math.Mat4,
    /// World-space direction toward the light.
    light: [3]f32 = .{ 0.42, 0.80, 0.43 },
};

/// What the swapchain actually negotiated. Reported verbatim: a request for
/// HDR that the surface did not offer must never read as HDR output.
pub const OutputStats = struct {
    format: u32,
    color_space: u32,
    hdr: bool,
    encoding: OutputEncoding,
    luminance_scale: f32,
    sdr_white_nits: f32,
    /// The mastering volume actually reached the compositor.
    metadata_set: bool,
    /// Backend color-space / HDR-metadata extension availability.
    colorspace_ext: bool,
    metadata_ext: bool,
};

/// Fence-completed occlusion evidence for the depth pass. A depth-tested
/// draw that silently produced nothing — wrong winding, an inverted compare,
/// a mesh address reading zeroes — still costs the same on the CPU and still
/// validates clean. This is the number that would catch it.
pub const SceneStats = struct {
    /// Samples that passed the depth test across `frames` measured frames.
    samples_passed: u64,
    frames: u64,
    /// True when the count is exact (`occlusionQueryPrecise`); otherwise the
    /// spec only promises non-zero for "something passed".
    precise: bool,
};

/// Falsifiable evidence for the bindless path: what the pipeline layout
/// declares, and how much of the address table the shaders actually received.
pub const BindlessStats = struct {
    descriptor_sets: u32,
    push_constant_bytes: u32,
    /// 3/3 once the immutable outline table is uploaded.
    resources_resolved: u32,
    resources_total: u32,
};

/// Fence-completed GPU timestamp evidence for analytic text preparation and
/// rendering. Totals deliberately stay raw: callers can report averages
/// without losing the measured sample count or observed overlap duration.
pub const AnalyticStats = struct {
    compute_ns: u64,
    graphics_ns: u64,
    overlap_ns: u64,
    overlap_frames: u64,
    samples: u64,
    independent_queue: bool,
};

/// Monotonic nanoseconds. The latency overlay and frame pacing sample this;
/// it must never go backwards within a process. (The Vulkan backend keeps its
/// own clock_gettime-based copy for Linux byte-compatibility; both feeds are
/// interchangeable monotonic nanosecond counters.)
pub fn monotonicNowNs() u64 {
    if (@import("builtin").os.tag == .windows) {
        var frequency: std.os.windows.LARGE_INTEGER = undefined;
        var counter: std.os.windows.LARGE_INTEGER = undefined;
        _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&frequency).toBool();
        _ = std.os.windows.ntdll.RtlQueryPerformanceCounter(&counter).toBool();
        if (frequency <= 0) return 0;
        // counter * ns_per_s overflows u64 once QPC crosses ~30 min of
        // uptime at a 10 MHz frequency; split whole seconds from remainder.
        const c = @as(u64, @intCast(counter));
        const f = @as(u64, @intCast(frequency));
        return (c / f) * std.time.ns_per_s + (c % f) * std.time.ns_per_s / f;
    }
    // Linux (and other POSIX hosts): CLOCK_MONOTONIC via the raw syscall, so
    // this needs no libc and matches the Linux backend's feed.
    var ts: std.posix.timespec = undefined;
    const rc = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    if (std.os.linux.errno(rc) != .SUCCESS) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

test "monotonicNowNs is monotonic and nonzero" {
    const a = monotonicNowNs();
    // 0.16 removed std.Thread.sleep; a clock spin is enough to prove the
    // reading moves forward.
    while (monotonicNowNs() - a < std.time.ns_per_ms) {}
    const b = monotonicNowNs();
    try std.testing.expect(a > 0);
    try std.testing.expect(b >= a);
}

test "renderer seam defaults are backend-neutral" {
    const options: Options = .{};
    try std.testing.expectEqual(HdrRequest.off, options.hdr);
    try std.testing.expectEqual(@as(f32, default_sdr_white_nits), options.sdr_white_nits);
    try std.testing.expectEqual(@as(f32, default_text_sharpen), options.text_sharpen);
    try std.testing.expect(!options.depth);

    const frame: FrameStats = .{ .acquire_wait_ns = 1, .submit_ns = 2, .submit_end_ns = 3 };
    try std.testing.expectEqual(@as(u64, 0), frame.present_sync_ns);
    try std.testing.expectEqual(@as(u64, 0), frame.present_sync_samples);
    try std.testing.expectEqual(@as(u64, 0), frame.present_sync_misses);
}
