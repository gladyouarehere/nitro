//! Raw Vulkan 1.3 renderer: solid quads and atlas-free analytic Bezier text.
//!
//! Two frame slots own persistent-mapped vertices/indices/glyph jobs, a
//! device-local prepared-curve buffer, command buffers and a fence. Waiting
//! that fence protects ALL slot reuse, including compute resources. With an
//! independent compute queue, graphics waits compute_done at FRAGMENT_SHADER
//! before sampling coefficients. When compute and graphics are the same queue,
//! preparation is recorded at the head of the graphics command buffer and a
//! COMPUTE_SHADER→FRAGMENT_SHADER memory barrier replaces the extra submission.
//! Immutable font curves and jobs are read-only on their consumer queues;
//! cross-family buffers use CONCURRENT sharing (no ownership-transfer stalls).
//! Compute transforms each visible glyph's exact curves into screen-local
//! polynomial coefficients and conservative bounds once, instead of once per
//! fragment. Compute N is independent of graphics N-1. Prefer a dedicated
//! compute family, otherwise a second graphics-family queue; single-queue
//! hardware uses one fused submission and correctly reports no overlap.
//!
//! Timestamp queries bracket compute and fragment→graphics-complete intervals.
//! Fence-completed results measure actual intersections with previous graphics;
//! merely having independent queues is never reported as observed concurrency.
//! CPU input→submit remains exact; Wayland photon estimation lives in run.zig.
//!
//! Swapchain acquisition waits at COLOR_ATTACHMENT_OUTPUT. Each swapchain
//! image owns its present-ready semaphore; each frame owns image_available.
//! Layout transitions remain explicit (UNDEFINED→COLOR_ATTACHMENT→PRESENT).
//! Resize rebuilds swapchain objects; device loss recreates all device state,
//! drops the frame, and asks the caller to upload immutable outlines again.
//! NITRO_FAULT_DEVICE_LOST[_SITE/_REPEAT] exercises the same recovery path.
//!
//! Resources are bindless: there is no descriptor set layout, pool, or set.
//! Every buffer a shader reads is reached through its 64-bit device address,
//! pushed once per submission in the `Resources` table that shares the push
//! constant block with the screen transform. Adding a GPU resource is a field
//! here plus a member in the shader's block — no layout, pool size, write
//! loop, or per-frame bind. (Sampled images cannot be addressed this way; the
//! day one appears it gets a single UPDATE_AFTER_BIND partially-bound array
//! in set 0, and the address table stays exactly as it is.)
//!
//! The 3D pass is a genuine per-pass toggle (decision #4): with `depth` off
//! there is no depth image, no mesh pipeline and one rendering scope, exactly
//! as before. With it on, a frame carrying a scene renders pass 1 (colour
//! CLEAR + depth CLEAR, reverse-Z, GREATER, back faces culled) and then the
//! 2D pass over it with loadOp LOAD, so UI and labels compose on top of the
//! depth-tested geometry without ever sharing its state. Mesh vertices are
//! pulled by device address like everything else; the pass owns a second,
//! smaller pipeline layout so neither push constant block constrains the
//! other.
//!
//! No texture atlas, subpixel cache, frame-time glyph baking, or per-frame GPU
//! allocation. Exact box-filter integration of line/quadratic/cubic outlines
//! is performed in quad_text.frag. Vertex layout remains frozen at 20 bytes.
//! Debug builds request validation and debug-utils when available.
const std = @import("std");
const builtin = @import("builtin");
const batcher = @import("../ui/batcher.zig");
const capture_mod = @import("capture.zig");
const mesh_mod = @import("../ui/mesh.zig");
const math = @import("../core/math.zig");
const outline = @import("../text/outline.zig");

// Share the generated bindings with vulkan_load.zig (see vulkan_c.zig).
const c = @import("vulkan_c.zig").c;
const vk = @import("vulkan_load.zig");
const sdl = @import("c_sdl");

/// VK_MAKE_API_VERSION(0, 1, 3, 0) — function-like macros do not translate.
const vk_api_version_1_3: u32 = (1 << 22) | (3 << 12);

const debug_build = builtin.mode == .debug;

const validation_layer = "VK_LAYER_KHRONOS_validation";
const debug_utils_ext = "VK_EXT_debug_utils";
const swapchain_ext = "VK_KHR_swapchain";
/// Instance extension. Without it the WSI enumerates ONLY SRGB_NONLINEAR
/// pairs, so every HDR color space is invisible to surface-format queries.
const swapchain_colorspace_ext = "VK_EXT_swapchain_colorspace";
/// Device extension carrying the mastering-display volume to the compositor.
const hdr_metadata_ext = "VK_EXT_hdr_metadata";

/// C enum/flag constants translate as `c_int`; the translated enum typedefs
/// are `c_uint` (or `c_int` for VkResult). Adapt at the boundary once, here.
/// One-element pointer for C APIs taking `[*c]const T` with count 1.
/// (Anonymous `&.{x}` literals do not reliably coerce to C pointers.)
inline fn one(comptime T: type, value: T) *const [1]T {
    return &[_]T{value};
}

inline fn u(comptime v: c_int) c_uint {
    return @intCast(v);
}

/// Maps a VkResult into a Zig error. Anything >= 0 (VK_SUCCESS, VK_INCOMPLETE
/// on fully-populated buffers) is success.
fn check(res: c.VkResult) !void {
    if (res >= 0) return;
    return switch (res) {
        c.VK_ERROR_OUT_OF_HOST_MEMORY => error.OutOfHostMemory,
        c.VK_ERROR_OUT_OF_DEVICE_MEMORY => error.OutOfDeviceMemory,
        c.VK_ERROR_INITIALIZATION_FAILED => error.InitializationFailed,
        c.VK_ERROR_DEVICE_LOST => error.DeviceLost,
        c.VK_ERROR_MEMORY_MAP_FAILED => error.MemoryMapFailed,
        c.VK_ERROR_LAYER_NOT_PRESENT => error.LayerNotPresent,
        c.VK_ERROR_EXTENSION_NOT_PRESENT => error.ExtensionNotPresent,
        c.VK_ERROR_FEATURE_NOT_PRESENT => error.FeatureNotPresent,
        c.VK_ERROR_TOO_MANY_OBJECTS => error.TooManyObjects,
        c.VK_ERROR_FORMAT_NOT_SUPPORTED => error.FormatNotSupported,
        else => error.VulkanError,
    };
}

/// Monotonic nanoseconds via libc (CLOCK_MONOTONIC == 1 on the Linux ABI;
/// the enum constant does not survive translate-c, the ABI value does).
/// musl's cImport renders struct_timespec opaque, so the layout is declared
/// here — two isize fields, identical on every Linux ABI we target.
pub fn monotonicNowNs() u64 {
    const Timespec = extern struct { tv_sec: isize, tv_nsec: isize };
    var ts: Timespec = undefined;
    _ = c.clock_gettime(1, @ptrCast(&ts));
    return @as(u64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(ts.tv_nsec));
}

// ---------------------------------------------------------------------------
// Pure helpers (no Vulkan state — unit-tested below and reusable by the
// headless test suite).
// ---------------------------------------------------------------------------
fn supportsCoreDynamicRendering(api_version: u32, dynamic_rendering: c.VkBool32) bool {
    const major = (api_version >> 22) & 0x7f;
    const minor = (api_version >> 12) & 0x3ff;
    return (major > 1 or (major == 1 and minor >= 3)) and
        dynamic_rendering == c.VK_TRUE;
}

fn validatePipelineFormat(format: c.VkFormat) !void {
    if (format == u(c.VK_FORMAT_UNDEFINED))
        return error.PipelineFormatUndefined;
}

/// The pipelines are specialized on the attachment format AND on who applies
/// the transfer function, so either changing invalidates them.
fn pipelineReplacementRequired(
    has_pipelines: bool,
    current_format: c.VkFormat,
    current_encoding: OutputEncoding,
    selected_format: c.VkFormat,
    selected_encoding: OutputEncoding,
) bool {
    return has_pipelines and
        (current_format != selected_format or current_encoding != selected_encoding);
}

// Shared seam types live in types.zig so the Windows D3D12 backend (dx12.zig)
// and this backend present them identically through src/gpu/root.zig.
pub const types = @import("types.zig");

pub const OutputEncoding = types.OutputEncoding;
pub const HdrRequest = types.HdrRequest;

/// A negotiated swapchain output configuration.
pub const Output = struct {
    format: c.VkFormat,
    color_space: c.VkColorSpaceKHR,
    encoding: OutputEncoding,
    /// True only for a color space this renderer knows how to drive with
    /// correct blending — currently scRGB (EXTENDED_SRGB_LINEAR) alone.
    hdr: bool,
};

pub const scrgb_reference_nits = types.scrgb_reference_nits;
pub const default_sdr_white_nits = types.default_sdr_white_nits;

fn isSrgbFormat(format: c.VkFormat) bool {
    return switch (format) {
        u(c.VK_FORMAT_R8G8B8A8_SRGB), u(c.VK_FORMAT_B8G8R8A8_SRGB) => true,
        else => false,
    };
}

/// Surface-format pick. HDR first when requested: scRGB
/// (R16G16B16A16_SFLOAT + EXTENDED_SRGB_LINEAR) is the one HDR color space
/// this renderer drives, because it is the only one whose stored values are
/// linear — hardware blending is then correct in a single pass. An HDR10/PQ
/// attachment would blend in PQ-encoded space, which mangles antialiased
/// edges and alpha fades, and needs an offscreen linear pass we do not have.
///
/// SDR then prefers an `_SRGB` format (hardware OETF, linear blending) over
/// the legacy `_UNORM` + SRGB_NONLINEAR pair, which still works but blends in
/// encoded space. Returns null only for an empty list; a caller that demanded
/// HDR checks `hdr` on the result.
pub fn pickOutputFormat(
    formats: []const c.VkSurfaceFormatKHR,
    request: HdrRequest,
) ?Output {
    if (formats.len == 0) return null;
    const srgb_nonlinear: c.VkColorSpaceKHR = u(c.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR);
    const scrgb: c.VkColorSpaceKHR = u(c.VK_COLOR_SPACE_EXTENDED_SRGB_LINEAR_EXT);
    const rgba16f: c.VkFormat = u(c.VK_FORMAT_R16G16B16A16_SFLOAT);
    const bgra_srgb: c.VkFormat = u(c.VK_FORMAT_B8G8R8A8_SRGB);
    const rgba_srgb: c.VkFormat = u(c.VK_FORMAT_R8G8B8A8_SRGB);
    const bgra_unorm: c.VkFormat = u(c.VK_FORMAT_B8G8R8A8_UNORM);
    const rgba_unorm: c.VkFormat = u(c.VK_FORMAT_R8G8B8A8_UNORM);

    if (request != .off) {
        for (formats) |f| if (f.format == rgba16f and f.colorSpace == scrgb)
            return .{ .format = f.format, .color_space = f.colorSpace, .encoding = .passthrough, .hdr = true };
    }
    for (formats) |f| if (f.format == bgra_srgb and f.colorSpace == srgb_nonlinear)
        return .{ .format = f.format, .color_space = f.colorSpace, .encoding = .passthrough, .hdr = false };
    for (formats) |f| if (f.format == rgba_srgb and f.colorSpace == srgb_nonlinear)
        return .{ .format = f.format, .color_space = f.colorSpace, .encoding = .passthrough, .hdr = false };
    for (formats) |f| if (f.format == bgra_unorm and f.colorSpace == srgb_nonlinear)
        return .{ .format = f.format, .color_space = f.colorSpace, .encoding = .srgb_encode, .hdr = false };
    for (formats) |f| if (f.format == rgba_unorm and f.colorSpace == srgb_nonlinear)
        return .{ .format = f.format, .color_space = f.colorSpace, .encoding = .srgb_encode, .hdr = false };
    for (formats) |f| if (isSrgbFormat(f.format))
        return .{ .format = f.format, .color_space = f.colorSpace, .encoding = .passthrough, .hdr = false };
    for (formats) |f| if (f.format == bgra_unorm or f.format == rgba_unorm)
        return .{ .format = f.format, .color_space = f.colorSpace, .encoding = .srgb_encode, .hdr = false };
    const first = formats[0];
    return .{
        .format = first.format,
        .color_space = first.colorSpace,
        .encoding = if (isSrgbFormat(first.format)) .passthrough else .srgb_encode,
        .hdr = false,
    };
}

/// The linear scale that places SDR white at `sdr_white_nits` on an scRGB
/// swapchain. SDR output never rescales — its attachment IS the SDR range.
pub fn outputLuminanceScale(hdr: bool, sdr_white_nits: f32) f32 {
    if (!hdr) return 1.0;
    if (!std.math.isFinite(sdr_white_nits) or sdr_white_nits <= 0) return 1.0;
    return sdr_white_nits / scrgb_reference_nits;
}

/// sRGB EOTF (IEC 61966-2-1). Kept in lockstep with the GLSL in quad.vert.
pub fn srgbToLinear(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0;
    const s = std.math.clamp(value, 0.0, 1.0);
    return if (s <= 0.04045) s / 12.92 else std.math.pow(f32, (s + 0.055) / 1.055, 2.4);
}

/// The clear value the attachment needs, given a UI color authored in
/// sRGB-encoded terms. A passthrough attachment wants linear light (the
/// hardware, or the display, applies the transfer function); a manual-encode
/// attachment is written raw, so it wants the encoded value unchanged.
pub fn clearColorFor(srgb: [4]f32, encoding: OutputEncoding, scale: f32) [4]f32 {
    if (encoding == .srgb_encode) return srgb;
    return .{
        srgbToLinear(srgb[0]) * scale,
        srgbToLinear(srgb[1]) * scale,
        srgbToLinear(srgb[2]) * scale,
        srgb[3],
    };
}

/// Present-mode pick: MAILBOX (triple-buffer, no tearing, lowest latency)
/// first, FIFO (vsync; mandatory in every implementation) as the fallback.
/// Returns null for an empty list.
pub fn pickPresentMode(modes: []const c.VkPresentModeKHR) ?c.VkPresentModeKHR {
    if (modes.len == 0) return null;
    const mailbox: c.VkPresentModeKHR = u(c.VK_PRESENT_MODE_MAILBOX_KHR);
    for (modes) |m| if (m == mailbox) return m;
    return u(c.VK_PRESENT_MODE_FIFO_KHR);
}

/// Swapchain extent: use the surface's current extent unless it is the
/// "undefined" sentinel (some platforms defer to the window size), in which
/// case clamp the fallback window size into the supported range.
pub fn pickSwapExtent(
    caps: c.VkSurfaceCapabilitiesKHR,
    fallback: c.VkExtent2D,
) c.VkExtent2D {
    if (caps.currentExtent.width != std.math.maxInt(u32)) return caps.currentExtent;
    return .{
        .width = std.math.clamp(
            fallback.width,
            caps.minImageExtent.width,
            @max(caps.minImageExtent.width, caps.maxImageExtent.width),
        ),
        .height = std.math.clamp(
            fallback.height,
            caps.minImageExtent.height,
            @max(caps.minImageExtent.height, caps.maxImageExtent.height),
        ),
    };
}

/// The bindless resource table: the 64-bit device address of every buffer the
/// shaders read this submission. Shaders declare the matching members with
/// explicit push-constant offsets, so a stage takes only the pointers it uses
/// (compute takes all three; text.vert takes `jobs`; quad_text.frag takes
/// `prepared`; the solid pipeline takes none).
pub const Resources = extern struct {
    /// Immutable font curve table (`outlines` — compute reads).
    outlines: u64 = 0,
    /// This frame slot's glyph jobs (compute + text.vert read).
    jobs: u64 = 0,
    /// This frame slot's prepared coefficients (compute writes, fragment reads).
    prepared: u64 = 0,
    pixels: u64 = 0,
};

/// Push constants, matching the `PC` blocks in quad.vert, text.vert,
/// quad_text.frag and glyph.comp. One range spanning vertex, fragment and
/// compute: every pipeline shares this layout, so the block is pushed once per
/// command buffer and stays valid across pipeline binds. Offsets are contract
/// with the shaders (screen 0, output 16, outlines 32, jobs 40, prepared 48).
pub const PushConstants = extern struct {
    /// (2/w, 2/h, -1, -1) — the pixel→NDC transform below.
    screen: [4]f32,
    /// x = linear luminance scale (1.0 in SDR); y = the text coverage
    /// sharpening dial read by quad_text.frag (0 = exact area). z/w are
    /// padding that keeps the GLSL side a plain vec4.
    output: [4]f32,
    /// Device addresses; see `Resources`.
    resources: Resources = .{},
};

/// Pixel→NDC push constant for quad.vert. With Vulkan's standard positive
/// viewport height, NDC y=-1 is the framebuffer top and y=+1 is the bottom:
/// u_screen = (2/w, 2/h, -1, -1) maps y-down pixel coordinates directly.
/// Thus (0,0) → (-1,-1) top-left and (w,h) → (+1,+1) bottom-right.
pub fn screenPushConstant(width: u32, height: u32) [4]f32 {
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    return .{ 2.0 / w, 2.0 / h, -1.0, -1.0 };
}

pub fn pushConstantsFor(
    width: u32,
    height: u32,
    luminance_scale: f32,
    text_sharpen: f32,
    resources: Resources,
) PushConstants {
    return .{
        .screen = screenPushConstant(width, height),
        .output = .{ luminance_scale, clampSharpen(text_sharpen), 0, 0 },
        .resources = resources,
    };
}

/// Keeps a bad value out of the shader: the dial is a blend factor, and
/// anything outside [0,1] (or a NaN) would make coverage meaningless.
pub fn clampSharpen(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0;
    return std.math.clamp(value, 0.0, 1.0);
}

/// Default coverage sharpening, chosen by measurement rather than taste.
/// Sweeping it against FreeType rendering the same face at the same em size,
/// and measuring what share of a line's ink lands in half-covered "fringe"
/// pixels rather than solid ones:
///
///     FreeType (hinted)   fringe 0.409   solid 0.579
///     0.0 (exact area)    fringe 0.470   solid 0.523
///     0.3                 fringe 0.417   solid 0.575
///     0.5                 fringe 0.399   solid 0.590
///     1.0                 fringe 0.293   solid 0.691
///
/// Exact area puts noticeably more ink in the fringe than a hinting engine
/// does, which is what "soft" looks like; 0.4 interpolates onto FreeType's
/// balance. Higher is available and deliberately not the default — past this
/// the text is HARDER than a hinted renderer, which is a different lie.
pub const default_text_sharpen = types.default_text_sharpen;

/// The one push constant range. Declared over every stage that reads the
/// block: `vkCmdPushConstants` must name all stages of every range it covers,
/// so both the graphics and the compute command buffer push this exact mask.
const push_constant_stages: c.VkShaderStageFlags =
    u(c.VK_SHADER_STAGE_VERTEX_BIT | c.VK_SHADER_STAGE_FRAGMENT_BIT | c.VK_SHADER_STAGE_COMPUTE_BIT);

/// Descriptor sets in the shared pipeline layout. Zero is the bindless claim
/// itself, so it configures the layout and is reported by `bindlessStats`
/// from this one place rather than asserted twice.
const pipeline_set_count: u32 = 0;

/// The exact vertex-shader transform, as a pure function (kept in lockstep
/// with shaders/quad.vert and screenPushConstant).
pub fn pixelToNdc(px: f32, py: f32, width: u32, height: u32) [2]f32 {
    const pc = screenPushConstant(width, height);
    return .{ px * pc[0] + pc[2], py * pc[1] + pc[3] };
}

/// Batch scissor rect (pixel space, y-down) → VkRect2D, clamped to the
/// swapchain extent. Pixel and framebuffer y both increase downward.
pub fn scissorRect(r: batcher.Rect, extent: c.VkExtent2D) c.VkRect2D {
    const max_x: f32 = @floatFromInt(extent.width);
    const max_y: f32 = @floatFromInt(extent.height);
    const x0 = @max(0.0, r.x);
    const y0 = @max(0.0, r.y);
    const x1 = @min(max_x, r.x + r.w);
    const y1 = @min(max_y, r.y + r.h);
    return .{
        .offset = .{
            .x = @intFromFloat(x0),
            .y = @intFromFloat(y0),
        },
        .extent = .{
            .width = @intFromFloat(@max(0.0, x1 - x0)),
            .height = @intFromFloat(@max(0.0, y1 - y0)),
        },
    };
}

// ---------------------------------------------------------------------------
// Hand-rolled GPU memory allocator (decision #13)
// ---------------------------------------------------------------------------

const MemPool = struct {
    type_index: u32,
    memory: c.VkDeviceMemory,
    size: u64,
    used: u64 = 0,
    mapped: ?[*]u8 = null,
};

const GpuAllocator = struct {
    gpa: std.mem.Allocator,
    device: c.VkDevice = null,
    mem_props: c.VkPhysicalDeviceMemoryProperties = std.mem.zeroes(c.VkPhysicalDeviceMemoryProperties),
    pools: std.ArrayList(MemPool) = .empty,
    families: [2]u32 = .{ 0, 0 },

    /// One vkAllocateMemory per pool; pools are generous so a session needs
    /// only a handful (well under the usual 4096 maxMemoryAllocationCount).
    const min_pool_size: u64 = 16 << 20; // 16 MiB
    /// Conservative bump alignment; real requirements (from vkGet*MemoryRequirements)
    /// are honored per allocation, this is the floor.
    const alloc_align: u64 = 256;

    const BufferAlloc = struct {
        buffer: c.VkBuffer,
        /// Offset within the pool's device memory (and within `mapped`).
        offset: u64,
        pool_idx: usize,
        size: u64,
        /// Pool base pointer when the pool's memory type is host-visible
        /// (persistent mapping; add `offset`).
        mapped: ?[*]u8,
        /// GPU-visible address of byte 0 of `buffer`, for buffers created
        /// with SHADER_DEVICE_ADDRESS usage; 0 for the rest (vertex and index
        /// buffers are still bound by the fixed-function stages). This is what
        /// the shaders dereference instead of a descriptor.
        address: u64 = 0,
    };

    fn deinit(self: *GpuAllocator) void {
        if (self.device != null) {
            for (self.pools.items) |p| vk.vkFreeMemory(self.device, p.memory, null);
        }
        self.pools.deinit(self.gpa);
        self.* = .{ .gpa = self.gpa };
    }

    fn memoryTypeIndex(
        self: *const GpuAllocator,
        type_bits: u32,
        required: c.VkMemoryPropertyFlags,
    ) ?u32 {
        var i: u32 = 0;
        while (i < self.mem_props.memoryTypeCount) : (i += 1) {
            const has_bit = (type_bits & (@as(u32, 1) << @intCast(i))) != 0;
            const props = self.mem_props.memoryTypes[i].propertyFlags;
            if (has_bit and (props & required) == required) return i;
        }
        return null;
    }

    /// Bump-allocates `size` bytes at `alignment` in a pool of `type_index`,
    /// creating (and persistently mapping, if host-visible) a pool when no
    /// existing one has room. Returns the pool index and byte offset.
    fn slot(
        self: *GpuAllocator,
        type_index: u32,
        size: u64,
        alignment: u64,
    ) !struct { pool_idx: usize, offset: u64 } {
        for (self.pools.items, 0..) |*p, idx| {
            if (p.type_index != type_index) continue;
            const aligned = std.mem.alignForward(u64, p.used, alignment);
            if (aligned + size <= p.size) {
                p.used = aligned + size;
                return .{ .pool_idx = idx, .offset = aligned };
            }
        }
        const pool_size = @max(min_pool_size, std.mem.alignForward(u64, size, alloc_align));
        // Every pool is address-capable: pools are bump-shared between
        // buffers, so a pool that later hands a slot to a SHADER_DEVICE_ADDRESS
        // buffer must already have been allocated with this flag.
        const flags_info = c.VkMemoryAllocateFlagsInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_FLAGS_INFO),
            .flags = u(c.VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT),
        };
        const alloc_info = c.VkMemoryAllocateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO),
            .pNext = &flags_info,
            .allocationSize = pool_size,
            .memoryTypeIndex = type_index,
        };
        var memory: c.VkDeviceMemory = null;
        try check(vk.vkAllocateMemory(self.device, &alloc_info, null, &memory));
        errdefer vk.vkFreeMemory(self.device, memory, null);
        try self.pools.append(self.gpa, .{
            .type_index = type_index,
            .memory = memory,
            .size = pool_size,
        });
        const p = &self.pools.items[self.pools.items.len - 1];
        // Persistent mapping for host-visible pools (decision #13: the
        // upload path is persistent-mapped, never per-frame vkMapMemory).
        const host_visible: c.VkMemoryPropertyFlags = @intCast(c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT);
        if ((self.mem_props.memoryTypes[type_index].propertyFlags & host_visible) != 0) {
            var ptr: ?*anyopaque = null;
            try check(vk.vkMapMemory(self.device, memory, 0, c.VK_WHOLE_SIZE, 0, &ptr));
            p.mapped = @ptrCast(ptr.?);
        }
        p.used = size; // offset 0, aligned by construction
        return .{ .pool_idx = self.pools.items.len - 1, .offset = 0 };
    }

    const ImageAlloc = struct {
        image: c.VkImage,
        view: c.VkImageView,
        /// Attachments own their memory outright (see `allocImage`).
        memory: c.VkDeviceMemory,
    };

    /// Attachment images get their OWN `vkAllocateMemory` instead of a slot in
    /// a bump pool. The pool allocator deliberately has no free, and a depth
    /// buffer is destroyed and rebuilt on every resize — from a pool that
    /// would leak a screenful of memory per resize. One allocation per
    /// attachment, released whole by `freeImage`.
    fn allocImage(
        self: *GpuAllocator,
        width: u32,
        height: u32,
        format: c.VkFormat,
        usage: c.VkImageUsageFlags,
        aspect: c.VkImageAspectFlags,
    ) !ImageAlloc {
        var image: c.VkImage = null;
        try check(vk.vkCreateImage(self.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO),
            .imageType = u(c.VK_IMAGE_TYPE_2D),
            .format = format,
            .extent = .{ .width = width, .height = height, .depth = 1 },
            .mipLevels = 1,
            .arrayLayers = 1,
            .samples = u(c.VK_SAMPLE_COUNT_1_BIT),
            .tiling = u(c.VK_IMAGE_TILING_OPTIMAL),
            .usage = usage,
            .sharingMode = u(c.VK_SHARING_MODE_EXCLUSIVE),
            .initialLayout = u(c.VK_IMAGE_LAYOUT_UNDEFINED),
        }, null, &image));
        errdefer vk.vkDestroyImage(self.device, image, null);

        var reqs: c.VkMemoryRequirements = undefined;
        vk.vkGetImageMemoryRequirements(self.device, image, &reqs);
        const type_index = self.memoryTypeIndex(
            reqs.memoryTypeBits,
            u(c.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT),
        ) orelse return error.NoVulkanMemoryType;
        var memory: c.VkDeviceMemory = null;
        try check(vk.vkAllocateMemory(self.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO),
            .allocationSize = reqs.size,
            .memoryTypeIndex = type_index,
        }, null, &memory));
        errdefer vk.vkFreeMemory(self.device, memory, null);
        try check(vk.vkBindImageMemory(self.device, image, memory, 0));

        var view: c.VkImageView = null;
        try check(vk.vkCreateImageView(self.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO),
            .image = image,
            .viewType = u(c.VK_IMAGE_VIEW_TYPE_2D),
            .format = format,
            .subresourceRange = .{ .aspectMask = aspect, .levelCount = 1, .layerCount = 1 },
        }, null, &view));
        return .{ .image = image, .view = view, .memory = memory };
    }

    fn freeImage(self: *GpuAllocator, img: ImageAlloc) void {
        vk.vkDestroyImageView(self.device, img.view, null);
        vk.vkDestroyImage(self.device, img.image, null);
        vk.vkFreeMemory(self.device, img.memory, null);
    }

    fn allocBuffer(
        self: *GpuAllocator,
        size: u64,
        usage: c.VkBufferUsageFlags,
        required_props: c.VkMemoryPropertyFlags,
    ) !BufferAlloc {
        const create_info = c.VkBufferCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO),
            .size = size,
            .usage = usage,
            .sharingMode = if (self.families[0] != self.families[1]) u(c.VK_SHARING_MODE_CONCURRENT) else u(c.VK_SHARING_MODE_EXCLUSIVE),
            .queueFamilyIndexCount = if (self.families[0] != self.families[1]) 2 else 0,
            .pQueueFamilyIndices = &self.families,
        };
        var buffer: c.VkBuffer = null;
        try check(vk.vkCreateBuffer(self.device, &create_info, null, &buffer));
        errdefer vk.vkDestroyBuffer(self.device, buffer, null);
        var reqs: c.VkMemoryRequirements = undefined;
        vk.vkGetBufferMemoryRequirements(self.device, buffer, &reqs);
        const type_index = self.memoryTypeIndex(reqs.memoryTypeBits, required_props) orelse
            return error.NoVulkanMemoryType;
        const s = try self.slot(type_index, reqs.size, @max(reqs.alignment, alloc_align));
        const pool = &self.pools.items[s.pool_idx];
        try check(vk.vkBindBufferMemory(self.device, buffer, pool.memory, s.offset));
        // The address is stable for the buffer's lifetime, so it is resolved
        // once here rather than per frame.
        const addressable = (usage & u(c.VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT)) != 0;
        return .{
            .buffer = buffer,
            .offset = s.offset,
            .pool_idx = s.pool_idx,
            .size = size,
            .mapped = pool.mapped,
            .address = if (addressable) vk.vkGetBufferDeviceAddress(self.device, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_BUFFER_DEVICE_ADDRESS_INFO),
                .buffer = buffer,
            }) else 0,
        };
    }
};

// ---------------------------------------------------------------------------
// Renderer
// ---------------------------------------------------------------------------

pub const FrameStats = types.FrameStats;

pub const Options = types.Options;

pub const Scene = types.Scene;

/// The mesh pass's own push constant block, matching `PC` in mesh.vert.
/// A separate, smaller block than the 2D one: the passes share no state, and
/// splitting them keeps both far below the 128-byte portable floor.
pub const MeshPushConstants = extern struct {
    view_projection: math.Mat4,
    /// x = linear luminance scale; yzw = light direction.
    params: [4]f32,
    /// Device address of the mesh vertex table.
    vertices: u64,
};

pub fn meshPushConstantsFor(scene: Scene, luminance_scale: f32, vertices: u64) MeshPushConstants {
    return .{
        .view_projection = scene.view_projection,
        .params = .{ luminance_scale, scene.light[0], scene.light[1], scene.light[2] },
        .vertices = vertices,
    };
}

/// Depth formats in preference order. D32_SFLOAT first: reverse-Z buys its
/// precision from a float exponent, so an integer format keeps the pipeline
/// correct but throws the benefit away. D16_UNORM is universally supported and
/// is the honest last resort.
pub const depth_format_candidates = [_]c.VkFormat{
    u(c.VK_FORMAT_D32_SFLOAT),
    u(c.VK_FORMAT_X8_D24_UNORM_PACK32),
    u(c.VK_FORMAT_D16_UNORM),
};

/// First supported candidate, or null when the device can attach none of them.
pub fn pickDepthFormat(supported: [depth_format_candidates.len]bool) ?c.VkFormat {
    for (depth_format_candidates, supported) |format, ok| {
        if (ok) return format;
    }
    return null;
}

pub const OutputStats = types.OutputStats;
pub const SceneStats = types.SceneStats;
pub const BindlessStats = types.BindlessStats;
pub const AnalyticStats = types.AnalyticStats;

// ---------------------------------------------------------------------------
// Device-loss fault injection (risk #5 verification)
// ---------------------------------------------------------------------------

/// The call site that fabricates the synthetic failure.
pub const FaultSite = enum {
    /// vkWaitForFences — the per-frame CPU throttle.
    fence,
    /// vkAcquireNextImageKHR.
    acquire,
    /// vkQueueSubmit.
    submit,
    /// vkQueuePresentKHR.
    present,
};

/// The exact value a resetting driver returns, so the injected failure is
/// mapped by `check`/`mapResult` like any other VkResult.
const device_lost_result: c.VkResult = c.VK_ERROR_DEVICE_LOST;

/// Env-gated synthetic device loss. Parsed once at init (`Renderer.init`);
/// `fire` is the only thing the frame path touches.
pub const FaultInjector = struct {
    /// Presented-frame serial (0-based) whose draw fabricates the failure.
    /// `disarmed` cannot be reached by a real serial, so the frame-path test
    /// needs no optional unwrap, no flag and no second field.
    armed_frame: u64 = disarmed,
    site: FaultSite = default_site,
    /// Injections left at `armed_frame`. A dropped frame does not advance the
    /// presented-frame serial, so `repeat` > 1 fires on that many consecutive
    /// draw attempts — back-to-back recovery.
    remaining: u32 = 0,

    /// 2^64-1 frames at 1000 fps is ~585 million years.
    pub const disarmed: u64 = std.math.maxInt(u64);
    /// Documented default site: the queue submit, where a driver reset is
    /// most commonly first reported.
    pub const default_site: FaultSite = .submit;

    pub const frame_env = "NITRO_FAULT_DEVICE_LOST";
    pub const site_env = "NITRO_FAULT_DEVICE_LOST_SITE";
    pub const repeat_env = "NITRO_FAULT_DEVICE_LOST_REPEAT";

    pub fn armed(self: FaultInjector) bool {
        return self.armed_frame != disarmed;
    }

    /// Pure spec → config. An absent frame spec disarms (the feature is off),
    /// and so does ANY present-but-unparsable spec: a typo must never inject
    /// at a site or frame the operator did not ask for.
    pub fn parse(
        frame_spec: ?[]const u8,
        site_spec: ?[]const u8,
        repeat_spec: ?[]const u8,
    ) FaultInjector {
        const spec = frame_spec orelse return .{};
        const frame = std.fmt.parseInt(u64, spec, 10) catch return .{};
        if (frame == disarmed) return .{};
        const site = if (site_spec) |s|
            std.meta.stringToEnum(FaultSite, s) orelse return .{}
        else
            default_site;
        const repeat: u32 = if (repeat_spec) |r|
            std.fmt.parseInt(u32, r, 10) catch return .{}
        else
            1;
        if (repeat == 0) return .{};
        return .{ .armed_frame = frame, .site = site, .remaining = repeat };
    }

    /// Frame-path test, and the whole state machine. Disarmed cost is one
    /// compare of two already-loaded integers; `site` is comptime, so the
    /// second compare folds into the branch and is only reached on the armed
    /// serial. Consumes one injection when it fires and disarms for good once
    /// `remaining` is exhausted.
    pub inline fn fire(self: *FaultInjector, comptime site: FaultSite, serial: u64) bool {
        if (self.armed_frame != serial) return false;
        if (self.site != site) return false;
        self.remaining -= 1;
        if (self.remaining == 0) self.armed_frame = disarmed;
        return true;
    }

    /// The renderer's only environment read, performed once at init.
    fn fromEnv() FaultInjector {
        return parse(envValue(frame_env), envValue(site_env), envValue(repeat_env));
    }

    /// Absent and empty are the same thing: unset.
    fn envValue(comptime name: [:0]const u8) ?[]const u8 {
        const raw = std.c.getenv(name.ptr) orelse return null;
        const value = std.mem.span(raw);
        return if (value.len == 0) null else value;
    }
};

const frames_in_flight = 2;

/// Per-frame-in-flight capacity of the persistent-mapped batch buffers
/// (~209k vertices / ~1M u16 indices). Batches exceeding this are rejected
/// with error.BatchTooLarge — the batcher's u16 index cap keeps real frames
/// far below.
const frame_vertex_bytes: u64 = 4 << 20;
const frame_index_bytes: u64 = 2 << 20;

/// Usage for every shader-visible buffer: a storage buffer that also hands out
/// its device address, which is how the shaders reach it (there is no
/// descriptor). SHADER_DEVICE_ADDRESS also pins the address for the buffer's
/// lifetime, so `Resources` can be built from cached values.
const storage_usage: c.VkBufferUsageFlags =
    u(c.VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | c.VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT);

const Frame = struct {
    command_buffer: c.VkCommandBuffer = null,
    /// Signals "swapchain image acquired" for this frame slot.
    image_available: c.VkSemaphore = null,
    /// Per-frame fence: throttles CPU reuse of this slot (see sync model).
    fence: c.VkFence = null,
    /// Persistent-mapped host-visible batch buffers (this frame slot only).
    /// Optional so a partially-initialized frame deinitializes safely.
    vertices: ?GpuAllocator.BufferAlloc = null,
    indices: ?GpuAllocator.BufferAlloc = null,
    jobs: ?GpuAllocator.BufferAlloc = null,
    pixels: ?GpuAllocator.BufferAlloc = null,
    image_id: ?u64 = null,
    curves: ?GpuAllocator.BufferAlloc = null,
    compute_command: c.VkCommandBuffer = null,
    compute_done: c.VkSemaphore = null,
    queries: c.VkQueryPool = null,
    /// One occlusion query bracketing the depth pass; null unless 3D is on.
    occlusion: c.VkQueryPool = null,
    submitted: bool = false,
};

/// Everything device-scoped: destroyed and rebuilt wholesale on device loss.
const Dev = struct {
    device: c.VkDevice = null,
    graphics_family: u32 = 0,
    present_family: u32 = 0,
    graphics_queue: c.VkQueue = null,
    present_queue: c.VkQueue = null,
    compute_family: u32 = 0,
    compute_queue: c.VkQueue = null,
    compute_pool: c.VkCommandPool = null,
    compute_pipeline: c.VkPipeline = null,
    outlines: ?GpuAllocator.BufferAlloc = null,
    timestamp_period: f32 = 1,
    timestamp_bits: u32 = 0,
    allocator: GpuAllocator = undefined,
    cmd_pool: c.VkCommandPool = null,
    pipe_layout: c.VkPipelineLayout = null,
    pipe_solid: c.VkPipeline = null,
    pipe_text: c.VkPipeline = null,
    pipe_image: c.VkPipeline = null,
    /// Depth-tested 3D pass (decision #4). All null/absent unless
    /// `Options.depth` asked for it.
    pipe_layout_mesh: c.VkPipelineLayout = null,
    pipe_mesh: c.VkPipeline = null,
    depth_format: c.VkFormat = 0,
    /// One depth attachment per frame slot: two frames are in flight at once
    /// and a shared depth image would be a write-write race between them.
    /// Extent-scoped, so they live and die with the swapchain.
    depth: [frames_in_flight]?GpuAllocator.ImageAlloc = .{ null, null },
    /// Mesh geometry, uploaded once per device lifetime like the outlines.
    mesh_vertices: ?GpuAllocator.BufferAlloc = null,
    mesh_indices: ?GpuAllocator.BufferAlloc = null,
    mesh_index_count: u32 = 0,
    swapchain: c.VkSwapchainKHR = null,
    /// One-shot framebuffer readback, copied while the swapchain image is
    /// still acquired and owned by the graphics queue.
    capture_staging: ?GpuAllocator.BufferAlloc = null,
    capture_bytes: u64 = 0,
    capture_ready: bool = false,
    capture_supported: bool = false,
    format: c.VkFormat = 0,
    /// The negotiated output configuration behind `format` (color space,
    /// who applies the transfer function, and whether it is an HDR space).
    output: Output = .{
        .format = 0,
        .color_space = 0,
        .encoding = .passthrough,
        .hdr = false,
    },
    /// Linear scale placing SDR white at the requested display level.
    luminance_scale: f32 = 1.0,
    /// True once vkSetHdrMetadataEXT accepted this swapchain's mastering
    /// volume. False whenever the extension is absent or output is SDR.
    hdr_metadata_set: bool = false,
    /// VK_EXT_hdr_metadata was enabled on the device.
    hdr_metadata_ext: bool = false,
    present_mode: c.VkPresentModeKHR = 0,
    extent: c.VkExtent2D = .{},
    images: []c.VkImage = &.{},
    views: []c.VkImageView = &.{},
    /// Signals rendering completion, indexed by the acquired swapchain image.
    present_ready: []c.VkSemaphore = &.{},
    frames: [frames_in_flight]Frame = .{ .{}, .{} },
};

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    /// SDL_Window* as received from the platform shell (kept for extent
    /// queries on swapchain rebuild).
    sdl_window: *anyopaque,

    instance: c.VkInstance = null,
    surface: c.VkSurfaceKHR = null,
    physical_device: c.VkPhysicalDevice = null,
    debug_messenger: c.VkDebugUtilsMessengerEXT = null,
    // VK_EXT_debug_utils dispatch (loaded via vkGetInstanceProcAddr; the
    // loader does not export extension functions statically).
    dbg_create: c.PFN_vkCreateDebugUtilsMessengerEXT = null,
    dbg_destroy: c.PFN_vkDestroyDebugUtilsMessengerEXT = null,
    dbg_set_name: c.PFN_vkSetDebugUtilsObjectNameEXT = null,
    /// VK_EXT_hdr_metadata dispatch (device-level; loaded after the device).
    set_hdr_metadata: c.PFN_vkSetHdrMetadataEXT = null,
    /// VK_EXT_swapchain_colorspace was enabled on the instance. Without it
    /// the WSI never reports an HDR color space, so HDR cannot be negotiated.
    colorspace_ext: bool = false,

    /// Output configuration, fixed at init and reapplied on every swapchain
    /// rebuild and device-loss recovery.
    options: Options = .{},

    dev: Dev = .{},

    /// Next frame slot to use (round-robin over frames_in_flight).
    frame_index: u32 = 0,
    /// A one-shot readback requested before the next draw.
    capture_armed: bool = false,
    /// Set when present reported OUT_OF_DATE/SUBOPTIMAL; rebuilt next draw.
    swapchain_dirty: bool = false,

    last_acquire_wait_ns: u64 = 0,
    last_submit_ns: u64 = 0,
    last_submit_end_ns: u64 = 0,

    /// Successfully presented frames since process start; survives a device
    /// loss, and is the "frame N" the fault injector arms against.
    frames_presented: u64 = 0,
    /// Completed device-loss recoveries (destroy + re-init) this session.
    /// Surfaced by the run loop as `device_lost_recoveries`.
    device_lost_recoveries: u64 = 0,
    /// Synthetic device loss; configured once, from init.
    fault: FaultInjector = .{},

    /// Timestamp evidence, collected only after the owning frame fence.
    gpu_compute_ns: u64 = 0,
    gpu_graphics_ns: u64 = 0,
    gpu_overlap_ns: u64 = 0,
    gpu_overlap_frames: u64 = 0,
    gpu_samples: u64 = 0,
    previous_graphics: [2]u64 = .{ 0, 0 },

    /// Depth-pass occlusion evidence, collected at the same fence.
    depth_samples_passed: u64 = 0,
    depth_query_frames: u64 = 0,
    occlusion_precise: bool = false,

    // Embedded SPIR-V (the orchestrator compiles shaders/*.glsl with
    // glslangValidator into these paths before any build).
    const quad_vert_spv align(4) = @embedFile("shaders/quad.vert.spv").*;
    const image_frag_spv align(4) = @embedFile("shaders/image.frag.spv").*;
    const quad_solid_frag_spv align(4) = @embedFile("shaders/quad_solid.frag.spv").*;
    const quad_text_frag_spv align(4) = @embedFile("shaders/quad_text.frag.spv").*;
    const text_vert_spv align(4) = @embedFile("shaders/text.vert.spv").*;
    const glyph_comp_spv align(4) = @embedFile("shaders/glyph.comp.spv").*;
    const mesh_vert_spv align(4) = @embedFile("shaders/mesh.vert.spv").*;
    const mesh_frag_spv align(4) = @embedFile("shaders/mesh.frag.spv").*;

    // ------------------------------------------------------------------ //

    pub fn init(
        allocator: std.mem.Allocator,
        sdl_window: *anyopaque,
        options: Options,
    ) !Renderer {
        // Runtime-load Vulkan before anything touches a vk.* symbol — the
        // validation-layer probe below runs before vkCreateInstance.
        try vk.load();
        // The renderer's ONLY environment lookup: the frame path compares
        // integers that already live in this struct (perf contract rule 2/3).
        const fault = FaultInjector.fromEnv();
        if (fault.armed()) std.debug.print(
            "nitro/vulkan: device-loss fault injection armed — site={s} frame={d} repeat={d}\n",
            .{ @tagName(fault.site), fault.armed_frame, fault.remaining },
        );
        var r: Renderer = .{
            .gpa = allocator,
            .sdl_window = sdl_window,
            .fault = fault,
            .options = options,
        };
        errdefer r.deinit();

        // -- instance -------------------------------------------------
        var ext_count: u32 = 0;
        const sdl_exts = sdl.SDL_Vulkan_GetInstanceExtensions(&ext_count) orelse
            return error.InstanceExtensionsUnavailable;
        // SDL's list + VK_EXT_debug_utils in debug builds (naming/messenger)
        // + VK_EXT_swapchain_colorspace, without which the WSI reports only
        // SRGB_NONLINEAR pairs and no HDR color space can ever be selected.
        r.colorspace_ext = options.hdr != .off and
            instanceExtensionAvailable(swapchain_colorspace_ext);
        if (options.hdr == .on and !r.colorspace_ext)
            return error.HdrColorSpaceUnsupported;
        var ext_names: [16][*:0]const u8 = undefined;
        const extra: u32 = @as(u32, @intFromBool(debug_build)) +
            @as(u32, @intFromBool(r.colorspace_ext));
        if (ext_count + extra > ext_names.len)
            return error.TooManyInstanceExtensions;
        for (0..ext_count) |i| ext_names[i] = @ptrCast(sdl_exts[i]);
        var enabled_ext_count: u32 = ext_count;
        if (debug_build) {
            ext_names[enabled_ext_count] = debug_utils_ext;
            enabled_ext_count += 1;
        }
        if (r.colorspace_ext) {
            ext_names[enabled_ext_count] = swapchain_colorspace_ext;
            enabled_ext_count += 1;
        }

        // Validation layer only if present on the host (it is not, here).
        var layer_names: [1][*:0]const u8 = .{validation_layer};
        var enabled_layer_count: u32 = 0;
        if (debug_build and instanceLayerAvailable(validation_layer)) {
            enabled_layer_count = 1;
        } else if (debug_build) {
            std.debug.print("nitro/vulkan: {s} not installed — continuing without validation\n", .{validation_layer});
        }

        var dbg_create_info: ?c.VkDebugUtilsMessengerCreateInfoEXT = null;
        if (debug_build) {
            dbg_create_info = .{
                .sType = u(c.VK_STRUCTURE_TYPE_DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT),
                .messageSeverity = u(
                    c.VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT |
                        c.VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT,
                ),
                .messageType = u(
                    c.VK_DEBUG_UTILS_MESSAGE_TYPE_GENERAL_BIT_EXT |
                        c.VK_DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT |
                        c.VK_DEBUG_UTILS_MESSAGE_TYPE_PERFORMANCE_BIT_EXT,
                ),
                .pfnUserCallback = debugCallback,
            };
        }

        const app_info = c.VkApplicationInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_APPLICATION_INFO),
            .pApplicationName = "nitro",
            .applicationVersion = 1,
            .pEngineName = "nitro",
            .engineVersion = 1,
            .apiVersion = vk_api_version_1_3,
        };
        const instance_info = c.VkInstanceCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO),
            .pNext = if (dbg_create_info) |*d| @ptrCast(d) else null,
            .pApplicationInfo = &app_info,
            .enabledLayerCount = enabled_layer_count,
            .ppEnabledLayerNames = if (enabled_layer_count > 0) @ptrCast(&layer_names) else null,
            .enabledExtensionCount = enabled_ext_count,
            .ppEnabledExtensionNames = @ptrCast(&ext_names),
        };
        try check(vk.vkCreateInstance(&instance_info, null, &r.instance));
        try vk.loadInstance(r.instance);

        r.dbg_create = @ptrCast(vk.vkGetInstanceProcAddr(r.instance, "vkCreateDebugUtilsMessengerEXT"));
        r.dbg_destroy = @ptrCast(vk.vkGetInstanceProcAddr(r.instance, "vkDestroyDebugUtilsMessengerEXT"));
        r.dbg_set_name = @ptrCast(vk.vkGetInstanceProcAddr(r.instance, "vkSetDebugUtilsObjectNameEXT"));

        if (debug_build) {
            // Standalone messenger for post-init reporting (the chained one
            // covered instance creation).
            if (r.dbg_create) |f| _ = f(r.instance, &dbg_create_info.?, null, &r.debug_messenger);
        }

        // -- surface (via SDL; extension list comes from SDL too) ------
        var surface: c.VkSurfaceKHR = null;
        if (!sdl.SDL_Vulkan_CreateSurface(
            @ptrCast(sdl_window),
            @ptrCast(r.instance),
            null,
            @ptrCast(&surface),
        )) return error.SdlSurfaceCreationFailed;
        r.surface = surface;

        // -- device and everything device-scoped ----------------------
        try r.initDevice();
        return r;
    }

    pub fn deinit(self: *Renderer) void {
        self.deinitDevice();
        if (self.instance != null) {
            if (self.surface != null)
                vk.vkDestroySurfaceKHR(self.instance, self.surface, null);
            if (self.debug_messenger != null)
                if (self.dbg_destroy) |f| f(self.instance, self.debug_messenger, null);
            vk.vkDestroyInstance(self.instance, null);
        }
        self.surface = null;
        self.instance = null;
        self.debug_messenger = null;
        self.physical_device = null;
    }

    pub fn stats(self: *const Renderer) FrameStats {
        return .{
            .acquire_wait_ns = self.last_acquire_wait_ns,
            .submit_ns = self.last_submit_ns,
            .submit_end_ns = self.last_submit_end_ns,
        };
    }

    /// What the swapchain actually negotiated — never what was requested.
    pub fn outputStats(self: *const Renderer) OutputStats {
        return .{
            .format = @intCast(self.dev.output.format),
            .color_space = @intCast(self.dev.output.color_space),
            .hdr = self.dev.output.hdr,
            .encoding = self.dev.output.encoding,
            .luminance_scale = self.dev.luminance_scale,
            .sdr_white_nits = if (self.dev.output.hdr)
                self.options.sdr_white_nits
            else
                scrgb_reference_nits,
            .metadata_set = self.dev.hdr_metadata_set,
            .colorspace_ext = self.colorspace_ext,
            .metadata_ext = self.dev.hdr_metadata_ext,
        };
    }

    /// The bindless resource table as the shaders received it, read from the
    /// first frame slot (both slots share the immutable outline address and
    /// differ only in which per-slot buffers they point at).
    pub fn bindlessStats(self: *const Renderer) BindlessStats {
        const table = self.resourcesFor(&self.dev.frames[0]);
        var resolved: u32 = 0;
        inline for (@typeInfo(Resources).@"struct".field_names) |name| {
            if (@field(table, name) != 0) resolved += 1;
        }
        return .{
            .descriptor_sets = pipeline_set_count,
            .push_constant_bytes = @sizeOf(PushConstants),
            .resources_resolved = resolved,
            .resources_total = @typeInfo(Resources).@"struct".field_names.len,
        };
    }

    pub fn analyticStats(self: *const Renderer) AnalyticStats {
        return .{
            .compute_ns = self.gpu_compute_ns,
            .graphics_ns = self.gpu_graphics_ns,
            .overlap_ns = self.gpu_overlap_ns,
            .overlap_frames = self.gpu_overlap_frames,
            .samples = self.gpu_samples,
            .independent_queue = self.dev.compute_queue != self.dev.graphics_queue,
        };
    }

    /// Explicit swapchain rebuild (resize notifications that bypass draw's
    /// internal handling). Safe to call any time the device is alive. A
    /// device loss here recovers exactly like one inside `draw` and is
    /// reported as error.DeviceLost, so the caller re-uploads its outlines.
    pub fn recreate(self: *Renderer) !void {
        self.swapchain_dirty = false;
        _ = vk.vkDeviceWaitIdle(self.dev.device);
        self.createSwapchain() catch |e| return self.mapDeviceLost(e);
    }

    /// Immutable exact font curves, uploaded once per device lifetime.
    /// No glyph lookup, zoom, or animation performs a raster/texture upload.
    pub fn uploadOutlines(self: *Renderer, curves: []const outline.Curve) !void {
        const dev = &self.dev;
        if (dev.outlines != null) return error.OutlinesAlreadyUploaded;
        const bytes = std.mem.sliceAsBytes(curves);
        if (bytes.len == 0) return error.EmptyOutlines;
        const buffer = try dev.allocator.allocBuffer(bytes.len, storage_usage, u(c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT));
        dev.outlines = buffer;
        @memcpy(buffer.mapped.?[@intCast(buffer.offset)..][0..bytes.len], bytes);
        // Nothing else to publish: the curve table's address is resolved by
        // the allocation and reaches every stage through the push constant
        // block. No descriptor write, and no per-frame-slot fan-out.
    }

    /// Hosted-program switch: replace the curve table in place when the new
    /// table fits. Runs between frames on a user tab switch, so waiting for
    /// idle is safe; a larger table grows the buffer once per new font.
    pub fn setOutlines(self: *Renderer, curves: []const outline.Curve) !void {
        const dev = &self.dev;
        if (dev.device == null) return error.OutlinesMissing;
        const bytes = std.mem.sliceAsBytes(curves);
        if (bytes.len == 0) return error.EmptyOutlines;
        check(vk.vkDeviceWaitIdle(dev.device)) catch |err| return self.mapDeviceLost(err);
        if (dev.outlines) |existing| {
            if (existing.size >= bytes.len) {
                @memcpy(existing.mapped.?[@intCast(existing.offset)..][0..bytes.len], bytes);
                return;
            }
        }
        const buffer = try dev.allocator.allocBuffer(bytes.len, storage_usage, u(c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT));
        if (dev.outlines) |existing| vk.vkDestroyBuffer(dev.device, existing.buffer, null);
        dev.outlines = buffer;
        @memcpy(buffer.mapped.?[@intCast(buffer.offset)..][0..bytes.len], bytes);
    }

    /// Immutable scene geometry for the depth-tested pass, uploaded once per
    /// device lifetime. Device loss asks the caller to upload it again, on the
    /// same contract as the outline table. Vertices are pulled by address in
    /// mesh.vert; only the indices are bound as a buffer.
    pub fn uploadMesh(
        self: *Renderer,
        vertices: []const mesh_mod.Vertex,
        indices: []const u32,
    ) !void {
        const dev = &self.dev;
        if (!self.options.depth) return error.DepthPassDisabled;
        if (dev.mesh_vertices != null) return error.MeshAlreadyUploaded;
        const vertex_bytes = std.mem.sliceAsBytes(vertices);
        const index_bytes = std.mem.sliceAsBytes(indices);
        if (vertex_bytes.len == 0 or index_bytes.len == 0) return error.EmptyMesh;
        for (indices) |index| {
            if (index >= vertices.len) return error.MeshIndexOutOfRange;
        }
        const host_visible = u(c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
            c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
        // Published to `dev` as each allocation succeeds, so a failure part
        // way through is still released by deinitDevice.
        const vertex_buffer = try dev.allocator.allocBuffer(vertex_bytes.len, storage_usage, host_visible);
        dev.mesh_vertices = vertex_buffer;
        @memcpy(vertex_buffer.mapped.?[@intCast(vertex_buffer.offset)..][0..vertex_bytes.len], vertex_bytes);
        const index_buffer = try dev.allocator.allocBuffer(
            index_bytes.len,
            u(c.VK_BUFFER_USAGE_INDEX_BUFFER_BIT),
            host_visible,
        );
        dev.mesh_indices = index_buffer;
        @memcpy(index_buffer.mapped.?[@intCast(index_buffer.offset)..][0..index_bytes.len], index_bytes);
        dev.mesh_index_count = @intCast(indices.len);
    }

    /// Arms a one-shot readback of the next frame. The copy is recorded in
    /// that frame's graphics command buffer, before the acquired swapchain
    /// image is released to the presentation engine.
    pub fn armCapture(self: *Renderer) !void {
        if (!self.dev.capture_supported) return error.CaptureUnsupported;
        _ = switch (self.dev.format) {
            u(c.VK_FORMAT_B8G8R8A8_SRGB),
            u(c.VK_FORMAT_B8G8R8A8_UNORM),
            u(c.VK_FORMAT_R8G8B8A8_SRGB),
            u(c.VK_FORMAT_R8G8B8A8_UNORM),
            => {},
            else => return error.CaptureFormatUnsupported,
        };
        if (self.capture_armed) return;
        if (self.dev.capture_staging != null) return error.CaptureAlreadyPending;
        self.capture_armed = true;
    }

    /// The pixels copied from the armed frame, packed RGBA8, top row first.
    /// Waiting here is acceptable: capture is an explicit one-shot debug
    /// operation, never part of ordinary presentation.
    pub fn captureFrame(self: *Renderer, allocator: std.mem.Allocator) ![]u8 {
        const dev = &self.dev;
        if (!dev.capture_ready) return error.NothingCaptured;
        const staging = dev.capture_staging orelse return error.NothingCaptured;
        const swizzle = switch (dev.format) {
            u(c.VK_FORMAT_B8G8R8A8_SRGB), u(c.VK_FORMAT_B8G8R8A8_UNORM) => true,
            u(c.VK_FORMAT_R8G8B8A8_SRGB), u(c.VK_FORMAT_R8G8B8A8_UNORM) => false,
            else => return error.CaptureFormatUnsupported,
        };
        try check(vk.vkDeviceWaitIdle(dev.device));

        const pixels = try allocator.alloc(u8, @intCast(dev.capture_bytes));
        errdefer allocator.free(pixels);
        const mapped = staging.mapped orelse return error.FrameBufferNotMapped;
        @memcpy(pixels, mapped[@intCast(staging.offset)..][0..pixels.len]);
        if (swizzle) capture_mod.bgraToRgba(pixels) else forceOpaque(pixels);
        vk.vkDestroyBuffer(dev.device, staging.buffer, null);
        dev.capture_staging = null;
        dev.capture_bytes = 0;
        dev.capture_ready = false;
        return pixels;
    }

    /// Swapchain alpha is undefined under an OPAQUE composite; a viewer would
    /// otherwise render the capture as see-through.
    fn forceOpaque(pixels: []u8) void {
        var i: usize = 3;
        while (i < pixels.len) : (i += 4) pixels[i] = 0xff;
    }

    /// Extent of what `captureFrame` returns.
    pub fn captureExtent(self: *const Renderer) [2]u32 {
        return .{ self.dev.extent.width, self.dev.extent.height };
    }

    /// Occlusion evidence for the depth pass; `frames == 0` when 3D is off.
    pub fn sceneStats(self: *const Renderer) SceneStats {
        return .{
            .samples_passed = self.depth_samples_passed,
            .frames = self.depth_query_frames,
            .precise = self.occlusion_precise,
        };
    }

    /// The negotiated depth format, or 0 when the 3D pass is off.
    pub fn depthFormat(self: *const Renderer) u32 {
        return @intCast(self.dev.depth_format);
    }

    /// This frame slot's bindless address table. Every address was resolved
    /// once at allocation and is stable for the buffer's lifetime, so building
    /// the table is three loads per submission and no Vulkan call.
    fn resourcesFor(self: *const Renderer, frame: *const Frame) Resources {
        return .{
            .outlines = if (self.dev.outlines) |b| b.address else 0,
            .jobs = if (frame.jobs) |b| b.address else 0,
            .prepared = if (frame.curves) |b| b.address else 0,
            .pixels = if (frame.pixels) |b| b.address else 0,
        };
    }

    /// Acquire, copy into fence-protected persistent buffers, submit useful
    /// compute independently, then graphics waiting at the fragment consumer.
    /// OUT_OF_DATE rebuilds; device loss recreates and drops this frame.
    pub fn draw(self: *Renderer, batch: batcher.Batch, clear: [4]f32) !void {
        return self.drawScene(null, batch, clear);
    }

    /// `draw` with a depth-tested 3D pass underneath the UI. Passing null is
    /// identical to `draw`; passing a scene without `Options.depth` (or before
    /// `uploadMesh`) simply renders the 2D frame — the pass is a capability,
    /// not a mode switch that can strand a frame.
    pub fn drawScene(
        self: *Renderer,
        scene: ?Scene,
        batch: batcher.Batch,
        clear: [4]f32,
    ) !void {
        if (self.swapchain_dirty) {
            self.swapchain_dirty = false;
            self.recreateSwapchain() catch |e| return self.mapDeviceLost(e);
        }
        if (self.capture_armed) {
            const dev = &self.dev;
            if (!dev.capture_supported) return error.CaptureUnsupported;
            if (dev.capture_staging != null) return error.CaptureAlreadyPending;
            const bytes: u64 = @as(u64, dev.extent.width) * dev.extent.height * 4;
            dev.capture_staging = try dev.allocator.allocBuffer(
                bytes,
                u(c.VK_BUFFER_USAGE_TRANSFER_DST_BIT),
                u(c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT),
            );
            dev.capture_bytes = bytes;
            dev.capture_ready = false;
        }
        const dev = &self.dev;
        const frame = &dev.frames[self.frame_index];

        // ---- acquire section: the honest CPU throttle point ------------
        const acquire_start = monotonicNowNs();
        self.waitFrame(frame) catch |e| return self.mapDeviceLost(e);
        var image_index: u32 = 0;
        var acq = if (self.faultFires(.acquire))
            device_lost_result
        else
            vk.vkAcquireNextImageKHR(
                dev.device,
                dev.swapchain,
                ~@as(u64, 0),
                frame.image_available,
                null,
                &image_index,
            );
        if (acq == c.VK_ERROR_OUT_OF_DATE_KHR) {
            self.recreateSwapchain() catch |e| return self.mapDeviceLost(e);
            acq = vk.vkAcquireNextImageKHR(
                dev.device,
                dev.swapchain,
                ~@as(u64, 0),
                frame.image_available,
                null,
                &image_index,
            );
        }
        if (acq < 0) return self.mapDeviceLost(mapResult(acq));
        self.last_acquire_wait_ns = monotonicNowNs() - acquire_start;

        // The selected slot's fence protects both graphics and compute use.
        try self.copyBatch(frame, batch);
        // ---- record + submit -------------------------------------------
        self.last_submit_end_ns = 0;
        const submit_start = monotonicNowNs();
        self.recordAndSubmit(frame, scene, batch, clear, image_index) catch |e|
            return self.mapDeviceLost(e);
        self.last_submit_ns = self.last_submit_end_ns - submit_start;

        // ---- present ----------------------------------------------------
        const present_info = c.VkPresentInfoKHR{
            .sType = u(c.VK_STRUCTURE_TYPE_PRESENT_INFO_KHR),
            .waitSemaphoreCount = 1,
            .pWaitSemaphores = one(c.VkSemaphore, dev.present_ready[image_index]),
            .swapchainCount = 1,
            .pSwapchains = one(c.VkSwapchainKHR, dev.swapchain),
            .pImageIndices = one(u32, image_index),
        };
        const pres = if (self.faultFires(.present))
            device_lost_result
        else
            vk.vkQueuePresentKHR(dev.present_queue, &present_info);
        if (pres == c.VK_ERROR_OUT_OF_DATE_KHR or pres == c.VK_SUBOPTIMAL_KHR) {
            self.swapchain_dirty = true;
        } else if (pres < 0) {
            return self.mapDeviceLost(mapResult(pres));
        }

        if (self.capture_armed) {
            self.capture_armed = false;
            dev.capture_ready = true;
        }
        self.frames_presented += 1;
        self.frame_index = (self.frame_index + 1) % frames_in_flight;
    }

    // ------------------------------------------------------------------ //
    // Internals
    // ------------------------------------------------------------------ //

    /// One injected failure is indistinguishable from the driver's: the
    /// fabricated VkResult replaces the call's return value, and every
    /// mapping, propagation and recovery step below is the shared one.
    inline fn faultFires(self: *Renderer, comptime site: FaultSite) bool {
        if (!self.fault.fire(site, self.frames_presented)) return false;
        std.debug.print(
            "nitro/vulkan: fault injection — synthetic VK_ERROR_DEVICE_LOST at {s} on frame {d}\n",
            .{ @tagName(site), self.frames_presented },
        );
        return true;
    }

    fn waitFrame(self: *Renderer, frame: *Frame) !void {
        try check(if (self.faultFires(.fence))
            device_lost_result
        else
            vk.vkWaitForFences(
                self.dev.device,
                1,
                &frame.fence,
                c.VK_TRUE,
                ~@as(u64, 0),
            ));
        if (frame.submitted and self.dev.timestamp_bits != 0) {
            var ticks: [4]u64 = undefined;
            if (vk.vkGetQueryPoolResults(self.dev.device, frame.queries, 0, 4, @sizeOf(@TypeOf(ticks)), &ticks, @sizeOf(u64), u(c.VK_QUERY_RESULT_64_BIT)) == c.VK_SUCCESS) {
                const period: f64 = self.dev.timestamp_period;
                self.gpu_compute_ns += @intFromFloat(@as(f64, @floatFromInt(ticks[1] -| ticks[0])) * period);
                self.gpu_graphics_ns += @intFromFloat(@as(f64, @floatFromInt(ticks[3] -| ticks[2])) * period);
                const overlap = @min(ticks[1], self.previous_graphics[1]) -| @max(ticks[0], self.previous_graphics[0]);
                self.gpu_overlap_ns += @intFromFloat(@as(f64, @floatFromInt(overlap)) * period);
                if (overlap != 0) self.gpu_overlap_frames += 1;
                self.previous_graphics = .{ ticks[2], ticks[3] };
                self.gpu_samples += 1;
            }
        }
        if (frame.submitted and frame.occlusion != null) {
            var passed: u64 = 0;
            if (vk.vkGetQueryPoolResults(
                self.dev.device,
                frame.occlusion,
                0,
                1,
                @sizeOf(u64),
                &passed,
                @sizeOf(u64),
                u(c.VK_QUERY_RESULT_64_BIT),
            ) == c.VK_SUCCESS) {
                self.depth_samples_passed += passed;
                self.depth_query_frames += 1;
            }
        }
        try check(vk.vkResetFences(self.dev.device, 1, &frame.fence));
    }

    fn copyBatch(self: *Renderer, frame: *Frame, batch: batcher.Batch) !void {
        _ = self;
        const vbytes = std.mem.sliceAsBytes(batch.vertices);
        const ibytes = std.mem.sliceAsBytes(batch.indices);
        if (vbytes.len > frame_vertex_bytes or ibytes.len > frame_index_bytes)
            return error.BatchTooLarge;
        // Persistent mapping: one @memcpy per buffer, zero allocation.
        const v = frame.vertices orelse return error.FrameBufferNotMapped;
        const vdst = v.mapped orelse return error.FrameBufferNotMapped;
        @memcpy(vdst[@intCast(v.offset)..][0..vbytes.len], vbytes);
        const ix = frame.indices orelse return error.FrameBufferNotMapped;
        const idst = ix.mapped orelse return error.FrameBufferNotMapped;
        @memcpy(idst[@intCast(ix.offset)..][0..ibytes.len], ibytes);
        if (batch.image) |image| {
            if (frame.image_id == null or frame.image_id.? != image.id) {
                const pixels = frame.pixels orelse return error.FrameBuffersMissing;
                const bytes = std.mem.sliceAsBytes(image.pixels);
                if (bytes.len + 8 > batcher.image_capacity_bytes) return error.BatchTooLarge;
                const target = pixels.mapped.?[@intCast(pixels.offset)..];
                const dimensions = [2]u32{ image.width, image.height };
                @memcpy(target[0..8], std.mem.asBytes(&dimensions));
                @memcpy(target[8..][0..bytes.len], bytes);
                frame.image_id = image.id;
            }
        }
        const jobs = std.mem.sliceAsBytes(batch.glyphs);
        const dst = frame.jobs orelse return error.FrameBuffersMissing;
        if (jobs.len > 16384 * @sizeOf(batcher.GlyphJob)) return error.BatchTooLarge;
        @memcpy(dst.mapped.?[@intCast(dst.offset)..][0..jobs.len], jobs);
    }

    /// Records analytic-outline preparation into either the independent
    /// compute command buffer or, on a shared queue, the head of the graphics
    /// command buffer. Keeping this byte-identical between both paths avoids a
    /// slow fallback becoming a subtly different renderer.
    fn recordGlyphPreparation(
        dev: *const Dev,
        frame: *const Frame,
        command: c.VkCommandBuffer,
        pc: *const PushConstants,
        glyph_count: usize,
    ) void {
        if (dev.timestamp_bits != 0) {
            vk.vkCmdResetQueryPool(command, frame.queries, 0, 2);
            vk.vkCmdWriteTimestamp(command, u(c.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT), frame.queries, 0);
        }
        vk.vkCmdBindPipeline(command, u(c.VK_PIPELINE_BIND_POINT_COMPUTE), dev.compute_pipeline);
        vk.vkCmdPushConstants(
            command,
            dev.pipe_layout,
            push_constant_stages,
            0,
            @sizeOf(PushConstants),
            @ptrCast(pc),
        );
        if (glyph_count != 0) vk.vkCmdDispatch(command, @intCast(glyph_count), 1, 1);
        if (dev.timestamp_bits != 0)
            vk.vkCmdWriteTimestamp(command, u(c.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT), frame.queries, 1);
    }

    fn recordAndSubmit(
        self: *Renderer,
        frame: *Frame,
        scene: ?Scene,
        batch: batcher.Batch,
        clear: [4]f32,
        image_index: u32,
    ) !void {
        const dev = &self.dev;
        const cmd = frame.command_buffer;
        if (dev.outlines == null) return error.OutlinesMissing;
        // One push constant value for both submissions: the pixel→NDC
        // transform, the output luminance scale, and the bindless address
        // table for this frame slot.
        const pc = pushConstantsFor(
            dev.extent.width,
            dev.extent.height,
            dev.luminance_scale,
            self.options.text_sharpen,
            self.resourcesFor(frame),
        );
        const independent_compute = dev.compute_queue != dev.graphics_queue;
        if (independent_compute) {
            const compute = frame.compute_command;
            try check(vk.vkResetCommandBuffer(compute, 0));
            try check(vk.vkBeginCommandBuffer(compute, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO),
                .flags = u(c.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT),
            }));
            recordGlyphPreparation(dev, frame, compute, &pc, batch.glyphs.len);
            try check(vk.vkEndCommandBuffer(compute));
            try check(vk.vkQueueSubmit(dev.compute_queue, 1, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_SUBMIT_INFO),
                .commandBufferCount = 1,
                .pCommandBuffers = &frame.compute_command,
                .signalSemaphoreCount = 1,
                .pSignalSemaphores = &frame.compute_done,
            }, null));
        }

        try check(vk.vkResetCommandBuffer(cmd, 0));
        try check(vk.vkBeginCommandBuffer(cmd, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO),
            .flags = u(c.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT),
        }));

        if (!independent_compute) {
            recordGlyphPreparation(dev, frame, cmd, &pc, batch.glyphs.len);
            if (batch.glyphs.len != 0) {
                const prepared_barrier = c.VkMemoryBarrier{
                    .sType = u(c.VK_STRUCTURE_TYPE_MEMORY_BARRIER),
                    .srcAccessMask = u(c.VK_ACCESS_SHADER_WRITE_BIT),
                    .dstAccessMask = u(c.VK_ACCESS_SHADER_READ_BIT),
                };
                vk.vkCmdPipelineBarrier(
                    cmd,
                    u(c.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT),
                    u(c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT),
                    0,
                    1,
                    &prepared_barrier,
                    0,
                    null,
                    0,
                    null,
                );
            }
        }

        if (dev.timestamp_bits != 0) {
            vk.vkCmdResetQueryPool(cmd, frame.queries, 2, 2);
            vk.vkCmdWriteTimestamp(cmd, u(c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT), frame.queries, 2);
        }

        // Acquired image (contents discarded — we clear): UNDEFINED →
        // COLOR_ATTACHMENT_OPTIMAL. The acquire semaphore orders this
        // against the presentation engine's read.
        imgBarrier(
            cmd,
            dev.images[image_index],
            u(c.VK_IMAGE_LAYOUT_UNDEFINED),
            u(c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL),
            u(c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT),
            0,
            u(c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT),
            u(c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT),
            u(c.VK_IMAGE_ASPECT_COLOR_BIT),
        );

        // ---- pass 1: the depth-tested 3D scene, when there is one -------
        // Skipped entirely on a 2D frame, which then renders exactly the one
        // clearing pass it always did.
        const depth_pass = scene != null and dev.pipe_mesh != null and dev.mesh_index_count != 0;
        if (depth_pass) {
            const depth = dev.depth[self.frame_index] orelse return error.DepthAttachmentMissing;
            const vertices = dev.mesh_vertices orelse return error.MeshMissing;
            const indices = dev.mesh_indices orelse return error.MeshMissing;
            // Query pool resets must not happen inside a rendering scope.
            if (frame.occlusion != null) vk.vkCmdResetQueryPool(cmd, frame.occlusion, 0, 1);
            imgBarrier(
                cmd,
                depth.image,
                u(c.VK_IMAGE_LAYOUT_UNDEFINED),
                u(c.VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL),
                u(c.VK_PIPELINE_STAGE_EARLY_FRAGMENT_TESTS_BIT),
                0,
                u(c.VK_PIPELINE_STAGE_EARLY_FRAGMENT_TESTS_BIT),
                u(c.VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT),
                u(c.VK_IMAGE_ASPECT_DEPTH_BIT),
            );
            const color_attachment = c.VkRenderingAttachmentInfo{
                .sType = u(c.VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO),
                .imageView = dev.views[image_index],
                .imageLayout = u(c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL),
                .loadOp = u(c.VK_ATTACHMENT_LOAD_OP_CLEAR),
                .storeOp = u(c.VK_ATTACHMENT_STORE_OP_STORE),
                .clearValue = .{ .color = .{ .float32 = clearColorFor(
                    clear,
                    dev.output.encoding,
                    dev.luminance_scale,
                ) } },
            };
            // Reverse-Z: the far plane IS zero, so that is the clear value.
            const depth_attachment = c.VkRenderingAttachmentInfo{
                .sType = u(c.VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO),
                .imageView = depth.view,
                .imageLayout = u(c.VK_IMAGE_LAYOUT_DEPTH_ATTACHMENT_OPTIMAL),
                .loadOp = u(c.VK_ATTACHMENT_LOAD_OP_CLEAR),
                // Nothing reads depth after the pass; discarding lets a tiler
                // keep it on-chip.
                .storeOp = u(c.VK_ATTACHMENT_STORE_OP_DONT_CARE),
                .clearValue = .{ .depthStencil = .{ .depth = 0.0, .stencil = 0 } },
            };
            vk.vkCmdBeginRendering(cmd, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_RENDERING_INFO),
                .renderArea = .{ .extent = dev.extent },
                .layerCount = 1,
                .colorAttachmentCount = 1,
                .pColorAttachments = one(c.VkRenderingAttachmentInfo, color_attachment),
                .pDepthAttachment = &depth_attachment,
            });
            const full_viewport = [_]c.VkViewport{.{
                .width = @floatFromInt(dev.extent.width),
                .height = @floatFromInt(dev.extent.height),
                .minDepth = 0,
                .maxDepth = 1,
            }};
            const full_scissor = [_]c.VkRect2D{.{ .extent = dev.extent }};
            vk.vkCmdSetViewport(cmd, 0, 1, &full_viewport);
            vk.vkCmdSetScissor(cmd, 0, 1, &full_scissor);
            vk.vkCmdBindPipeline(cmd, u(c.VK_PIPELINE_BIND_POINT_GRAPHICS), dev.pipe_mesh);
            const mesh_pc = meshPushConstantsFor(scene.?, dev.luminance_scale, vertices.address);
            vk.vkCmdPushConstants(
                cmd,
                dev.pipe_layout_mesh,
                u(c.VK_SHADER_STAGE_VERTEX_BIT),
                0,
                @sizeOf(MeshPushConstants),
                @ptrCast(&mesh_pc),
            );
            // Indices are still fetched by the fixed-function stage — only
            // the vertex data is pulled by address.
            vk.vkCmdBindIndexBuffer(cmd, indices.buffer, 0, u(c.VK_INDEX_TYPE_UINT32));
            if (frame.occlusion != null) vk.vkCmdBeginQuery(
                cmd,
                frame.occlusion,
                0,
                if (self.occlusion_precise) u(c.VK_QUERY_CONTROL_PRECISE_BIT) else 0,
            );
            vk.vkCmdDrawIndexed(cmd, dev.mesh_index_count, 1, 0, 0, 0);
            if (frame.occlusion != null) vk.vkCmdEndQuery(cmd, frame.occlusion, 0);
            vk.vkCmdEndRendering(cmd);
        }

        const attachment = c.VkRenderingAttachmentInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO),
            .imageView = dev.views[image_index],
            .imageLayout = u(c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL),
            // The 3D pass, when it ran, already cleared and drew into this
            // image; the UI composes on top of it.
            .loadOp = if (depth_pass)
                u(c.VK_ATTACHMENT_LOAD_OP_LOAD)
            else
                u(c.VK_ATTACHMENT_LOAD_OP_CLEAR),
            .storeOp = u(c.VK_ATTACHMENT_STORE_OP_STORE),
            // `clear` is authored in the same sRGB-encoded terms as every UI
            // color; the attachment decides what it actually needs.
            .clearValue = .{ .color = .{ .float32 = clearColorFor(
                clear,
                dev.output.encoding,
                dev.luminance_scale,
            ) } },
        };
        // No depth attachment in v1 (decision #4: per-pass toggle when 3D
        // lands — add a pDepthAttachment here, not a new architecture).
        vk.vkCmdBeginRendering(cmd, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_RENDERING_INFO),
            .renderArea = .{ .extent = dev.extent },
            .layerCount = 1,
            .colorAttachmentCount = 1,
            .pColorAttachments = one(c.VkRenderingAttachmentInfo, attachment),
        });

        const viewport = [_]c.VkViewport{.{
            .x = 0,
            .y = 0,
            .width = @floatFromInt(dev.extent.width),
            .height = @floatFromInt(dev.extent.height),
            .minDepth = 0,
            .maxDepth = 1,
        }};
        vk.vkCmdSetViewport(cmd, 0, 1, &viewport);

        // Same transform and address table for every op this frame (set once;
        // all pipelines share the layout, so the push constant stays valid
        // across binds).
        vk.vkCmdPushConstants(
            cmd,
            dev.pipe_layout,
            push_constant_stages,
            0,
            @sizeOf(PushConstants),
            @ptrCast(&pc),
        );
        const vtx = frame.vertices orelse return error.FrameBuffersMissing;
        const idx = frame.indices orelse return error.FrameBuffersMissing;
        vk.vkCmdBindVertexBuffers(cmd, 0, 1, one(c.VkBuffer, vtx.buffer), one(c.VkDeviceSize, 0));
        vk.vkCmdBindIndexBuffer(cmd, idx.buffer, 0, u(c.VK_INDEX_TYPE_UINT16));

        var bound_pipeline: ?batcher.Pipeline = null;
        var bound_scissor: ?batcher.Rect = null;
        for (batch.ops) |op| {
            if (bound_pipeline == null or bound_pipeline.? != op.pipeline) {
                vk.vkCmdBindPipeline(cmd, u(c.VK_PIPELINE_BIND_POINT_GRAPHICS), switch (op.pipeline) {
                    .solid => dev.pipe_solid,
                    .text => dev.pipe_text,
                    .image => dev.pipe_image,
                });
                bound_pipeline = op.pipeline;
            }
            if (bound_scissor == null or !std.meta.eql(bound_scissor.?, op.scissor)) {
                const scissor = [_]c.VkRect2D{scissorRect(op.scissor, dev.extent)};
                vk.vkCmdSetScissor(cmd, 0, 1, &scissor);
                bound_scissor = op.scissor;
            }
            vk.vkCmdDrawIndexed(cmd, op.index_count, 1, op.first_index, 0, 0);
        }

        vk.vkCmdEndRendering(cmd);
        if (dev.timestamp_bits != 0)
            vk.vkCmdWriteTimestamp(cmd, u(c.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT), frame.queries, 3);

        if (self.capture_armed) {
            const staging = dev.capture_staging orelse return error.NothingCaptured;
            imgBarrier(
                cmd,
                dev.images[image_index],
                u(c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL),
                u(c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL),
                u(c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT),
                u(c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT),
                u(c.VK_PIPELINE_STAGE_TRANSFER_BIT),
                u(c.VK_ACCESS_TRANSFER_READ_BIT),
                u(c.VK_IMAGE_ASPECT_COLOR_BIT),
            );
            vk.vkCmdCopyImageToBuffer(
                cmd,
                dev.images[image_index],
                u(c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL),
                staging.buffer,
                1,
                &.{
                    .imageSubresource = .{
                        .aspectMask = u(c.VK_IMAGE_ASPECT_COLOR_BIT),
                        .layerCount = 1,
                    },
                    .imageExtent = .{
                        .width = dev.extent.width,
                        .height = dev.extent.height,
                        .depth = 1,
                    },
                },
            );
            imgBarrier(
                cmd,
                dev.images[image_index],
                u(c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL),
                u(c.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR),
                u(c.VK_PIPELINE_STAGE_TRANSFER_BIT),
                u(c.VK_ACCESS_TRANSFER_READ_BIT),
                u(c.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT),
                u(c.VK_ACCESS_MEMORY_READ_BIT),
                u(c.VK_IMAGE_ASPECT_COLOR_BIT),
            );
        } else {
            imgBarrier(
                cmd,
                dev.images[image_index],
                u(c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL),
                u(c.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR),
                u(c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT),
                u(c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT),
                u(c.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT),
                u(c.VK_ACCESS_MEMORY_READ_BIT),
                u(c.VK_IMAGE_ASPECT_COLOR_BIT),
            );
        }
        try check(vk.vkEndCommandBuffer(cmd));

        const wait_stages = [_]c.VkPipelineStageFlags{
            u(c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT),
            u(c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT),
        };
        const waits = [_]c.VkSemaphore{ frame.image_available, frame.compute_done };
        const submit_info = if (independent_compute)
            c.VkSubmitInfo{
                .sType = u(c.VK_STRUCTURE_TYPE_SUBMIT_INFO),
                .waitSemaphoreCount = waits.len,
                .pWaitSemaphores = &waits,
                .pWaitDstStageMask = &wait_stages,
                .commandBufferCount = 1,
                .pCommandBuffers = one(c.VkCommandBuffer, cmd),
                .signalSemaphoreCount = 1,
                .pSignalSemaphores = one(c.VkSemaphore, dev.present_ready[image_index]),
            }
        else
            c.VkSubmitInfo{
                .sType = u(c.VK_STRUCTURE_TYPE_SUBMIT_INFO),
                .waitSemaphoreCount = 1,
                .pWaitSemaphores = one(c.VkSemaphore, frame.image_available),
                .pWaitDstStageMask = one(c.VkPipelineStageFlags, u(c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT)),
                .commandBufferCount = 1,
                .pCommandBuffers = one(c.VkCommandBuffer, cmd),
                .signalSemaphoreCount = 1,
                .pSignalSemaphores = one(c.VkSemaphore, dev.present_ready[image_index]),
            };
        try check(if (self.faultFires(.submit))
            device_lost_result
        else
            vk.vkQueueSubmit(dev.graphics_queue, 1, &submit_info, frame.fence));
        frame.submitted = true;
        self.last_submit_end_ns = monotonicNowNs();
    }

    /// Full device-loss recovery (risk #5): destroy everything device-scoped,
    /// re-init from the surviving instance + surface. Returns error.DeviceLost
    /// so the caller knows the frame was dropped.
    fn recoverFromDeviceLoss(self: *Renderer) !void {
        self.deinitDevice();
        try self.initDevice();
    }

    fn mapDeviceLost(self: *Renderer, err: anyerror) anyerror {
        if (err == error.DeviceLost) {
            self.recoverFromDeviceLoss() catch |re| return re;
            self.device_lost_recoveries += 1;
            std.debug.print(
                "nitro/vulkan: device lost — device-scoped state recreated (recovery #{d})\n",
                .{self.device_lost_recoveries},
            );
            return error.DeviceLost;
        }
        return err;
    }

    fn mapResult(res: c.VkResult) anyerror {
        check(res) catch |e| return e;
        return error.VulkanError;
    }

    // ------------------------------------------------------------------ //
    // Instance-level helpers
    // ------------------------------------------------------------------ //

    /// VK_INCOMPLETE (>=0, so not an error) is fine: a truncated list only
    /// risks a false negative, which degrades to SDR rather than misreporting.
    fn instanceExtensionAvailable(name: []const u8) bool {
        var count: u32 = 0;
        if (vk.vkEnumerateInstanceExtensionProperties(null, &count, null) < 0) return false;
        var buf: [64]c.VkExtensionProperties = undefined;
        if (count > buf.len) count = buf.len;
        if (vk.vkEnumerateInstanceExtensionProperties(null, &count, &buf) < 0) return false;
        for (buf[0..count]) |e| {
            if (std.mem.eql(u8, std.mem.sliceTo(&e.extensionName, 0), name)) return true;
        }
        return false;
    }

    fn instanceLayerAvailable(name: []const u8) bool {
        var count: u32 = 0;
        if (vk.vkEnumerateInstanceLayerProperties(&count, null) != c.VK_SUCCESS) return false;
        var buf: [32]c.VkLayerProperties = undefined;
        if (count > buf.len) count = buf.len;
        if (vk.vkEnumerateInstanceLayerProperties(&count, &buf) != c.VK_SUCCESS) return false;
        for (buf[0..count]) |l| {
            if (std.mem.eql(u8, std.mem.sliceTo(&l.layerName, 0), name)) return true;
        }
        return false;
    }

    fn debugCallback(
        severity: c.VkDebugUtilsMessageSeverityFlagBitsEXT,
        message_types: c.VkDebugUtilsMessageTypeFlagsEXT,
        data: [*c]const c.VkDebugUtilsMessengerCallbackDataEXT,
        user_data: ?*anyopaque,
    ) callconv(.c) c.VkBool32 {
        _ = severity;
        _ = message_types;
        _ = user_data;
        std.debug.print("nitro/vulkan: {s}\n", .{std.mem.span(data.*.pMessage)});
        return c.VK_FALSE;
    }

    // ------------------------------------------------------------------ //
    // Device lifetime (built by initDevice, destroyed by deinitDevice —
    // the device-loss path reuses both)
    // ------------------------------------------------------------------ //

    const DeviceChoice = struct {
        pd: c.VkPhysicalDevice,
        graphics_family: u32,
        present_family: u32,
        compute_family: u32,
        compute_index: u32,
        timestamp_bits: u32,
    };

    /// Discrete-over-integrated pick among devices that support the
    /// swapchain extension and can present on some queue family. First
    /// highest score wins (deterministic).
    fn chooseDevice(self: *Renderer) !DeviceChoice {
        var count: u32 = 0;
        try check(vk.vkEnumeratePhysicalDevices(self.instance, &count, null));
        if (count == 0) return error.NoVulkanDevice;
        var pds: [16]c.VkPhysicalDevice = undefined;
        if (count > pds.len) count = pds.len;
        try check(vk.vkEnumeratePhysicalDevices(self.instance, &count, &pds));

        var best: ?DeviceChoice = null;
        var best_score: i32 = -1;
        for (pds[0..count], 0..) |pd, i| {
            var props: c.VkPhysicalDeviceProperties = undefined;
            vk.vkGetPhysicalDeviceProperties(pd, &props);

            var vulkan12_features = std.mem.zeroes(c.VkPhysicalDeviceVulkan12Features);
            vulkan12_features.sType = u(c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES);
            var vulkan13_features = std.mem.zeroes(c.VkPhysicalDeviceVulkan13Features);
            vulkan13_features.sType = u(c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES);
            vulkan13_features.pNext = @ptrCast(&vulkan12_features);
            var features2 = std.mem.zeroes(c.VkPhysicalDeviceFeatures2);
            features2.sType = u(c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2);
            features2.pNext = @ptrCast(&vulkan13_features);
            vk.vkGetPhysicalDeviceFeatures2(pd, &features2);

            if (!supportsCoreDynamicRendering(props.apiVersion, c.VK_TRUE)) {
                std.debug.print(
                    "nitro/vulkan: device {} rejected: API version 0x{x} is below required Vulkan 1.3\n",
                    .{ i, props.apiVersion },
                );
                continue;
            }
            if (!supportsCoreDynamicRendering(props.apiVersion, vulkan13_features.dynamicRendering)) {
                std.debug.print(
                    "nitro/vulkan: device {} rejected: Vulkan 1.3 dynamicRendering is unavailable\n",
                    .{i},
                );
                continue;
            }
            if (vulkan12_features.bufferDeviceAddress != c.VK_TRUE) {
                std.debug.print(
                    "nitro/vulkan: device {} rejected: bufferDeviceAddress is unavailable (the bindless resource path has no descriptor fallback)\n",
                    .{i},
                );
                continue;
            }
            if (!deviceHasSwapchainExt(self.gpa, pd)) {
                std.debug.print("nitro/vulkan: device {} rejected: no swapchain ext\n", .{i});
                continue;
            }
            const fams = findQueueFamilies(pd, self.surface) orelse {
                std.debug.print("nitro/vulkan: device {} rejected: no queue families\n", .{i});
                continue;
            };
            std.debug.print("nitro/vulkan: device {} accepted\n", .{i});
            const discrete: c.VkPhysicalDeviceType = u(c.VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU);
            const integrated: c.VkPhysicalDeviceType = u(c.VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU);
            const score: i32 = switch (props.deviceType) {
                discrete => 2,
                integrated => 1,
                else => 0,
            };
            if (score > best_score) {
                best_score = score;
                best = .{ .pd = pd, .graphics_family = fams.graphics, .present_family = fams.present, .compute_family = fams.compute, .compute_index = fams.compute_index, .timestamp_bits = fams.timestamp_bits };
            }
        }
        return best orelse error.NoVulkanDevice;
    }

    /// Reports which of `names` the device exposes, in order. The full list is
    /// heap-queried rather than scanned in a fixed buffer: NVIDIA exposes well
    /// over 200 device extensions, and a truncated scan silently loses the
    /// ones sorted late — VK_EXT_hdr_metadata among them.
    fn queryDeviceExtensions(
        gpa: std.mem.Allocator,
        pd: c.VkPhysicalDevice,
        names: []const []const u8,
        present: []bool,
    ) void {
        @memset(present, false);
        var count: u32 = 0;
        if (vk.vkEnumerateDeviceExtensionProperties(pd, null, &count, null) < 0) return;
        if (count == 0) return;
        const buf = gpa.alloc(c.VkExtensionProperties, count) catch return;
        defer gpa.free(buf);
        var n: u32 = count;
        if (vk.vkEnumerateDeviceExtensionProperties(pd, null, &n, buf.ptr) < 0) return;
        for (buf[0..@min(n, count)]) |ext| {
            const have = std.mem.sliceTo(&ext.extensionName, 0);
            for (names, 0..) |name, i| {
                if (std.mem.eql(u8, have, name)) present[i] = true;
            }
        }
    }

    fn deviceHasSwapchainExt(gpa: std.mem.Allocator, pd: c.VkPhysicalDevice) bool {
        var present: [1]bool = undefined;
        queryDeviceExtensions(gpa, pd, &.{swapchain_ext}, &present);
        return present[0];
    }

    const QueueFamilies = struct { graphics: u32, present: u32, compute: u32, compute_index: u32, timestamp_bits: u32 };

    /// Graphics family + a family that can present on `surface`. Prefers a
    /// single family that does both (the common discrete-GPU case); falls
    /// back to first graphics + first present-capable family.
    fn findQueueFamilies(pd: c.VkPhysicalDevice, surface: c.VkSurfaceKHR) ?QueueFamilies {
        var count: u32 = 0;
        vk.vkGetPhysicalDeviceQueueFamilyProperties(pd, &count, null);
        if (count == 0) return null;
        var fams: [32]c.VkQueueFamilyProperties = undefined;
        if (count > fams.len) count = fams.len;
        vk.vkGetPhysicalDeviceQueueFamilyProperties(pd, &count, &fams);

        const graphics_bit: c.VkQueueFlags = u(c.VK_QUEUE_GRAPHICS_BIT);
        var graphics: ?u32 = null;
        var present: ?u32 = null;
        for (0..count) |i| {
            var supports_present: c.VkBool32 = 0;
            if (vk.vkGetPhysicalDeviceSurfaceSupportKHR(pd, @intCast(i), surface, &supports_present) != c.VK_SUCCESS) continue;
            if (graphics == null and (fams[i].queueFlags & graphics_bit) != 0) graphics = @intCast(i);
            if (present == null and supports_present != 0) present = @intCast(i);
            if (graphics != null and present != null) break;
        }
        if (graphics == null) return null;
        // Prefer one family that both renders and presents: one queue, one
        // EXCLUSIVE-owned swapchain, no cross-family handoff.
        {
            var same_family_ok: c.VkBool32 = 0;
            if (vk.vkGetPhysicalDeviceSurfaceSupportKHR(pd, graphics.?, surface, &same_family_ok) == c.VK_SUCCESS and same_family_ok != 0) {
                present = graphics;
            }
        }
        if (present == null) {
            for (0..count) |i| {
                var s: c.VkBool32 = 0;
                if (vk.vkGetPhysicalDeviceSurfaceSupportKHR(pd, @intCast(i), surface, &s) != c.VK_SUCCESS) continue;
                if (s != 0) {
                    present = @intCast(i);
                    break;
                }
            }
        }
        var compute = graphics.?;
        var compute_index: u32 = if (fams[graphics.?].queueCount > 1) 1 else 0;
        for (fams[0..count], 0..) |family, i| {
            if ((family.queueFlags & u(c.VK_QUEUE_COMPUTE_BIT)) != 0 and
                (family.queueFlags & u(c.VK_QUEUE_GRAPHICS_BIT)) == 0)
            {
                compute = @intCast(i);
                compute_index = 0;
                break;
            }
        }
        if ((fams[compute].queueFlags & u(c.VK_QUEUE_COMPUTE_BIT)) == 0) return null;
        return .{
            .graphics = graphics.?,
            .present = present orelse return null,
            .compute = compute,
            .compute_index = compute_index,
            .timestamp_bits = @min(fams[graphics.?].timestampValidBits, fams[compute].timestampValidBits),
        };
    }

    fn initDevice(self: *Renderer) !void {
        self.last_submit_end_ns = 0;
        // Timestamp domains are device-scoped. Never compare the first
        // post-recovery compute interval with graphics ticks from the device
        // that was just lost.
        self.previous_graphics = .{ 0, 0 };
        // allocator field first: deinitDevice (error paths) touches it.
        self.dev = .{ .allocator = .{ .gpa = self.gpa } };
        errdefer self.deinitDevice();
        const dev = &self.dev;

        const choice = try self.chooseDevice();
        self.physical_device = choice.pd;
        dev.graphics_family = choice.graphics_family;
        dev.present_family = choice.present_family;
        dev.compute_family = choice.compute_family;
        dev.timestamp_bits = choice.timestamp_bits;
        if (self.options.depth) {
            var supported: [depth_format_candidates.len]bool = undefined;
            for (depth_format_candidates, 0..) |format, i| {
                var format_props: c.VkFormatProperties = undefined;
                vk.vkGetPhysicalDeviceFormatProperties(self.physical_device, format, &format_props);
                supported[i] = (format_props.optimalTilingFeatures &
                    u(c.VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT)) != 0;
            }
            dev.depth_format = pickDepthFormat(supported) orelse return error.NoDepthFormat;
        }
        var props: c.VkPhysicalDeviceProperties = undefined;
        vk.vkGetPhysicalDeviceProperties(self.physical_device, &props);
        dev.timestamp_period = props.limits.timestampPeriod;
        if (props.limits.timestampComputeAndGraphics == c.VK_FALSE)
            dev.timestamp_bits = 0;

        // -- device + queues ------------------------------------------
        const queue_prio = [_]f32{ 1.0, 1.0 };
        var queue_infos: [3]c.VkDeviceQueueCreateInfo = undefined;
        var queue_info_count: u32 = 0;
        queue_infos[0] = .{
            .sType = u(c.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO),
            .queueFamilyIndex = dev.graphics_family,
            .queueCount = if (choice.compute_family == dev.graphics_family) choice.compute_index + 1 else 1,
            .pQueuePriorities = &queue_prio,
        };
        queue_info_count = 1;
        if (dev.graphics_family != dev.present_family) {
            queue_infos[1] = .{
                .sType = u(c.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO),
                .queueFamilyIndex = dev.present_family,
                .queueCount = 1,
                .pQueuePriorities = &queue_prio,
            };
            queue_info_count = 2;
        }
        if (dev.compute_family != dev.graphics_family and dev.compute_family != dev.present_family) {
            queue_infos[queue_info_count] = .{
                .sType = u(c.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO),
                .queueFamilyIndex = dev.compute_family,
                .queueCount = 1,
                .pQueuePriorities = &queue_prio,
            };
            queue_info_count += 1;
        }
        // VK_EXT_hdr_metadata is requested only alongside a usable HDR color
        // space: the mastering volume it carries is meaningless on an SDR
        // swapchain, and enabling unused extensions buys nothing.
        var ext_present: [1]bool = undefined;
        queryDeviceExtensions(self.gpa, self.physical_device, &.{hdr_metadata_ext}, &ext_present);
        dev.hdr_metadata_ext = self.colorspace_ext and ext_present[0];
        var device_exts: [2][*:0]const u8 = .{ swapchain_ext, hdr_metadata_ext };
        const device_ext_count: u32 = if (dev.hdr_metadata_ext) 2 else 1;
        // Bindless: shaders dereference 64-bit addresses instead of reading
        // through descriptors, so this feature is as load-bearing as dynamic
        // rendering. chooseDevice already rejected devices without it.
        var vulkan12_features = std.mem.zeroes(c.VkPhysicalDeviceVulkan12Features);
        vulkan12_features.sType = u(c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES);
        vulkan12_features.bufferDeviceAddress = c.VK_TRUE;
        var vulkan13_features = std.mem.zeroes(c.VkPhysicalDeviceVulkan13Features);
        vulkan13_features.sType = u(c.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES);
        vulkan13_features.pNext = @ptrCast(&vulkan12_features);
        vulkan13_features.dynamicRendering = c.VK_TRUE;
        // Precise occlusion counts turn the depth pass's evidence from
        // "something drew" into an exact sample count. Optional: without it
        // the query still answers the question that matters.
        var base_features: c.VkPhysicalDeviceFeatures = undefined;
        vk.vkGetPhysicalDeviceFeatures(self.physical_device, &base_features);
        var enabled_features = std.mem.zeroes(c.VkPhysicalDeviceFeatures);
        if (self.options.depth and base_features.occlusionQueryPrecise == c.VK_TRUE) {
            enabled_features.occlusionQueryPrecise = c.VK_TRUE;
            self.occlusion_precise = true;
        }
        try check(vk.vkCreateDevice(self.physical_device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO),
            .pNext = @ptrCast(&vulkan13_features),
            .queueCreateInfoCount = queue_info_count,
            .pQueueCreateInfos = &queue_infos,
            .enabledExtensionCount = device_ext_count,
            .ppEnabledExtensionNames = @ptrCast(&device_exts),
            .pEnabledFeatures = &enabled_features,
        }, null, &dev.device));
        self.set_hdr_metadata = if (dev.hdr_metadata_ext)
            @ptrCast(vk.vkGetDeviceProcAddr(dev.device, "vkSetHdrMetadataEXT"))
        else
            null;
        vk.vkGetDeviceQueue(dev.device, dev.graphics_family, 0, &dev.graphics_queue);
        vk.vkGetDeviceQueue(dev.device, dev.present_family, 0, &dev.present_queue);
        vk.vkGetDeviceQueue(dev.device, dev.compute_family, choice.compute_index, &dev.compute_queue);
        std.debug.print("nitro/vulkan: analytic compute family={d} index={d} graphics={d} independent={any} timestamp_bits={d}\n", .{ dev.compute_family, choice.compute_index, dev.graphics_family, dev.compute_queue != dev.graphics_queue, dev.timestamp_bits });

        var mem_props: c.VkPhysicalDeviceMemoryProperties = undefined;
        vk.vkGetPhysicalDeviceMemoryProperties(self.physical_device, &mem_props);
        dev.allocator.device = dev.device;
        dev.allocator.mem_props = mem_props;
        dev.allocator.families = .{ dev.graphics_family, dev.compute_family };

        setName(dev.device, c.VK_OBJECT_TYPE_DEVICE, dev.device, "nitro device", self.dbg_set_name);
        setName(dev.device, c.VK_OBJECT_TYPE_QUEUE, dev.graphics_queue, "nitro graphics queue", self.dbg_set_name);

        // -- command pool ---------------------------------------------
        try check(vk.vkCreateCommandPool(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO),
            .flags = u(c.VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT),
            .queueFamilyIndex = dev.graphics_family,
        }, null, &dev.cmd_pool));

        try check(vk.vkCreateCommandPool(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO),
            .flags = u(c.VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT),
            .queueFamilyIndex = dev.compute_family,
        }, null, &dev.compute_pool));

        // One shared, set-less pipeline layout: both graphics pipelines and
        // the compute pipeline carry nothing but the push constant block, so
        // every resource a shader reads travels as an address inside it.
        try check(vk.vkCreatePipelineLayout(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO),
            .setLayoutCount = pipeline_set_count,
            .pSetLayouts = null,
            .pushConstantRangeCount = 1,
            .pPushConstantRanges = blk: {
                const push_ranges = [_]c.VkPushConstantRange{.{
                    .stageFlags = push_constant_stages,
                    .offset = 0,
                    .size = @sizeOf(PushConstants),
                }};
                break :blk &push_ranges;
            },
        }, null, &dev.pipe_layout));

        // The 3D pass owns a second layout. Its block is a camera matrix and
        // one address read by the vertex stage only, so neither pass has to
        // carry the other's bytes.
        if (self.options.depth) try check(vk.vkCreatePipelineLayout(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO),
            .setLayoutCount = pipeline_set_count,
            .pSetLayouts = null,
            .pushConstantRangeCount = 1,
            .pPushConstantRanges = blk: {
                const mesh_ranges = [_]c.VkPushConstantRange{.{
                    .stageFlags = u(c.VK_SHADER_STAGE_VERTEX_BIT),
                    .offset = 0,
                    .size = @sizeOf(MeshPushConstants),
                }};
                break :blk &mesh_ranges;
            },
        }, null, &dev.pipe_layout_mesh));

        // The real swapchain format must be committed before either dynamic-
        // rendering pipeline is created.
        try self.createSwapchain();
        try self.replacePipelines(dev.format, dev.output.encoding);
        const compute_module = try createShaderModule(dev.device, &glyph_comp_spv);
        defer vk.vkDestroyShaderModule(dev.device, compute_module, null);
        try check(vk.vkCreateComputePipelines(dev.device, null, 1, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO),
            .stage = .{ .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO), .stage = u(c.VK_SHADER_STAGE_COMPUTE_BIT), .module = compute_module, .pName = "main" },
            .layout = dev.pipe_layout,
        }, null, &dev.compute_pipeline));

        // -- per-frame-in-flight resources -------------------------------
        for (0..frames_in_flight) |i| {
            const frame = &dev.frames[i];
            frame.vertices = try dev.allocator.allocBuffer(
                frame_vertex_bytes,
                u(c.VK_BUFFER_USAGE_VERTEX_BUFFER_BIT),
                @intCast(c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT),
            );
            frame.indices = try dev.allocator.allocBuffer(
                frame_index_bytes,
                u(c.VK_BUFFER_USAGE_INDEX_BUFFER_BIT),
                @intCast(c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT),
            );
            frame.jobs = try dev.allocator.allocBuffer(16384 * @sizeOf(batcher.GlyphJob), storage_usage, u(c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT));
            frame.pixels = try dev.allocator.allocBuffer(batcher.image_capacity_bytes, storage_usage, u(c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT));
            frame.curves = try dev.allocator.allocBuffer(batcher.max_frame_curves * 64, storage_usage, u(c.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT));
            try check(vk.vkAllocateCommandBuffers(dev.device, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO),
                .commandPool = dev.compute_pool,
                .level = u(c.VK_COMMAND_BUFFER_LEVEL_PRIMARY),
                .commandBufferCount = 1,
            }, &frame.compute_command));
            try check(vk.vkCreateSemaphore(dev.device, &.{ .sType = u(c.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO) }, null, &frame.compute_done));
            if (self.options.depth) try check(vk.vkCreateQueryPool(dev.device, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO),
                .queryType = u(c.VK_QUERY_TYPE_OCCLUSION),
                .queryCount = 1,
            }, null, &frame.occlusion));
            if (dev.timestamp_bits != 0) try check(vk.vkCreateQueryPool(dev.device, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO),
                .queryType = u(c.VK_QUERY_TYPE_TIMESTAMP),
                .queryCount = 4,
            }, null, &frame.queries));
            try check(vk.vkAllocateCommandBuffers(dev.device, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO),
                .commandPool = dev.cmd_pool,
                .level = u(c.VK_COMMAND_BUFFER_LEVEL_PRIMARY),
                .commandBufferCount = 1,
            }, &frame.command_buffer));
            try check(vk.vkCreateSemaphore(dev.device, &.{ .sType = u(c.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO) }, null, &frame.image_available));
            try check(vk.vkCreateFence(dev.device, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO),
                .flags = u(c.VK_FENCE_CREATE_SIGNALED_BIT),
            }, null, &frame.fence));
            setName(dev.device, c.VK_OBJECT_TYPE_COMMAND_BUFFER, frame.command_buffer, "nitro frame cmd", self.dbg_set_name);
        }
    }

    fn deinitDevice(self: *Renderer) void {
        const dev = &self.dev;
        if (dev.device == null) return;
        _ = vk.vkDeviceWaitIdle(dev.device); // best effort — device loss skips this via caller

        self.destroySwapchainObjects();

        if (dev.outlines) |buffer| vk.vkDestroyBuffer(dev.device, buffer.buffer, null);
        if (dev.mesh_vertices) |buffer| vk.vkDestroyBuffer(dev.device, buffer.buffer, null);
        if (dev.mesh_indices) |buffer| vk.vkDestroyBuffer(dev.device, buffer.buffer, null);
        if (dev.capture_staging) |buffer| vk.vkDestroyBuffer(dev.device, buffer.buffer, null);
        if (dev.compute_pipeline != null) vk.vkDestroyPipeline(dev.device, dev.compute_pipeline, null);
        if (dev.compute_pool != null) vk.vkDestroyCommandPool(dev.device, dev.compute_pool, null);

        if (dev.pipe_solid != null) vk.vkDestroyPipeline(dev.device, dev.pipe_solid, null);
        if (dev.pipe_text != null) vk.vkDestroyPipeline(dev.device, dev.pipe_text, null);
        if (dev.pipe_image != null) vk.vkDestroyPipeline(dev.device, dev.pipe_image, null);
        if (dev.pipe_mesh != null) vk.vkDestroyPipeline(dev.device, dev.pipe_mesh, null);
        if (dev.pipe_layout != null) vk.vkDestroyPipelineLayout(dev.device, dev.pipe_layout, null);
        if (dev.pipe_layout_mesh != null)
            vk.vkDestroyPipelineLayout(dev.device, dev.pipe_layout_mesh, null);
        if (dev.cmd_pool != null) vk.vkDestroyCommandPool(dev.device, dev.cmd_pool, null);

        for (&dev.frames) |*frame| {
            if (frame.vertices) |v| vk.vkDestroyBuffer(dev.device, v.buffer, null);
            if (frame.indices) |ix| vk.vkDestroyBuffer(dev.device, ix.buffer, null);
            if (frame.jobs) |buffer| vk.vkDestroyBuffer(dev.device, buffer.buffer, null);
            if (frame.curves) |buffer| vk.vkDestroyBuffer(dev.device, buffer.buffer, null);
            if (frame.pixels) |buffer| vk.vkDestroyBuffer(dev.device, buffer.buffer, null);
            if (frame.compute_done != null) vk.vkDestroySemaphore(dev.device, frame.compute_done, null);
            if (frame.queries != null) vk.vkDestroyQueryPool(dev.device, frame.queries, null);
            if (frame.occlusion != null) vk.vkDestroyQueryPool(dev.device, frame.occlusion, null);
            if (frame.image_available != null) vk.vkDestroySemaphore(dev.device, frame.image_available, null);
            if (frame.fence != null) vk.vkDestroyFence(dev.device, frame.fence, null);
            frame.* = .{};
        }

        dev.allocator.deinit();
        vk.vkDestroyDevice(dev.device, null);
        dev.* = .{ .allocator = .{ .gpa = self.gpa } };
        // Device-scoped dispatch dies with the device; initDevice reloads it.
        self.set_hdr_metadata = null;
        self.physical_device = null;
    }
    const PipelineSet = struct {
        solid: c.VkPipeline,
        text: c.VkPipeline,
        image: c.VkPipeline,
        /// Null unless `Options.depth` built the 3D pass.
        mesh: c.VkPipeline = null,
    };

    fn createPipelines(
        self: *Renderer,
        format: c.VkFormat,
        encoding: OutputEncoding,
    ) !PipelineSet {
        try validatePipelineFormat(format);
        const dev = &self.dev;
        const vert_mod = try createShaderModule(dev.device, &quad_vert_spv);
        defer vk.vkDestroyShaderModule(dev.device, vert_mod, null);
        const solid_mod = try createShaderModule(dev.device, &quad_solid_frag_spv);
        defer vk.vkDestroyShaderModule(dev.device, solid_mod, null);
        const text_mod = try createShaderModule(dev.device, &quad_text_frag_spv);
        defer vk.vkDestroyShaderModule(dev.device, text_mod, null);
        const text_vert = try createShaderModule(dev.device, &text_vert_spv);
        defer vk.vkDestroyShaderModule(dev.device, text_vert, null);

        const solid = try self.createQuadPipeline(vert_mod, solid_mod, format, encoding);
        errdefer vk.vkDestroyPipeline(dev.device, solid, null);
        const text = try self.createQuadPipeline(text_vert, text_mod, format, encoding);
        errdefer vk.vkDestroyPipeline(dev.device, text, null);
        const image_mod = try createShaderModule(dev.device, &image_frag_spv);
        defer vk.vkDestroyShaderModule(dev.device, image_mod, null);
        const image = try self.createQuadPipeline(vert_mod, image_mod, format, encoding);
        errdefer vk.vkDestroyPipeline(dev.device, image, null);
        if (!self.options.depth) return .{ .solid = solid, .text = text, .image = image };

        const mesh_vert = try createShaderModule(dev.device, &mesh_vert_spv);
        defer vk.vkDestroyShaderModule(dev.device, mesh_vert, null);
        const mesh_frag = try createShaderModule(dev.device, &mesh_frag_spv);
        defer vk.vkDestroyShaderModule(dev.device, mesh_frag, null);
        const mesh = try self.createMeshPipeline(mesh_vert, mesh_frag, format, encoding);
        return .{ .solid = solid, .text = text, .image = image, .mesh = mesh };
    }

    /// The depth-tested pass: no vertex input state at all (mesh.vert pulls
    /// vertices by address), reverse-Z depth test, back faces culled with the
    /// clockwise front-face convention that ui/mesh.zig's projection test
    /// pins down. Opaque, so blending is off.
    fn createMeshPipeline(
        self: *Renderer,
        vert_module: c.VkShaderModule,
        frag_module: c.VkShaderModule,
        format: c.VkFormat,
        encoding: OutputEncoding,
    ) !c.VkPipeline {
        try validatePipelineFormat(format);
        const dev = &self.dev;
        const assembly = c.VkPipelineInputAssemblyStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO),
            .topology = u(c.VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST),
        };
        const dummy_viewport = [_]c.VkViewport{.{}};
        const dummy_scissor = [_]c.VkRect2D{.{}};
        const viewport_state = c.VkPipelineViewportStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO),
            .viewportCount = 1,
            .pViewports = &dummy_viewport,
            .scissorCount = 1,
            .pScissors = &dummy_scissor,
        };
        const raster_state = c.VkPipelineRasterizationStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO),
            .polygonMode = u(c.VK_POLYGON_MODE_FILL),
            .cullMode = u(c.VK_CULL_MODE_BACK_BIT),
            .frontFace = u(c.VK_FRONT_FACE_CLOCKWISE),
            .lineWidth = 1.0,
        };
        const multisample_state = c.VkPipelineMultisampleStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO),
            .rasterizationSamples = u(c.VK_SAMPLE_COUNT_1_BIT),
        };
        // Reverse-Z: nearer means GREATER, and the attachment cleared to 0.
        const depth_state = c.VkPipelineDepthStencilStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO),
            .depthTestEnable = c.VK_TRUE,
            .depthWriteEnable = c.VK_TRUE,
            .depthCompareOp = u(c.VK_COMPARE_OP_GREATER),
            .minDepthBounds = 0,
            .maxDepthBounds = 1,
        };
        const blend_attachment = c.VkPipelineColorBlendAttachmentState{
            .blendEnable = c.VK_FALSE,
            .colorWriteMask = u(
                c.VK_COLOR_COMPONENT_R_BIT | c.VK_COLOR_COMPONENT_G_BIT |
                    c.VK_COLOR_COMPONENT_B_BIT | c.VK_COLOR_COMPONENT_A_BIT,
            ),
        };
        const blend_state = c.VkPipelineColorBlendStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO),
            .attachmentCount = 1,
            .pAttachments = one(c.VkPipelineColorBlendAttachmentState, blend_attachment),
        };
        const dynamic_states = [_]c.VkDynamicState{
            u(c.VK_DYNAMIC_STATE_VIEWPORT),
            u(c.VK_DYNAMIC_STATE_SCISSOR),
        };
        const dynamic_state = c.VkPipelineDynamicStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO),
            .dynamicStateCount = dynamic_states.len,
            .pDynamicStates = &dynamic_states,
        };
        const rendering_info = c.VkPipelineRenderingCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO),
            .colorAttachmentCount = 1,
            .pColorAttachmentFormats = &format,
            .depthAttachmentFormat = dev.depth_format,
        };
        const encode_value: u32 = @backingInt(encoding);
        const spec_entries = [_]c.VkSpecializationMapEntry{.{
            .constantID = 0,
            .offset = 0,
            .size = @sizeOf(u32),
        }};
        const spec_info = c.VkSpecializationInfo{
            .mapEntryCount = spec_entries.len,
            .pMapEntries = &spec_entries,
            .dataSize = @sizeOf(u32),
            .pData = @ptrCast(&encode_value),
        };
        const shader_stages = [_]c.VkPipelineShaderStageCreateInfo{
            .{
                .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO),
                .stage = u(c.VK_SHADER_STAGE_VERTEX_BIT),
                .module = vert_module,
                .pName = "main",
            },
            .{
                .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO),
                .stage = u(c.VK_SHADER_STAGE_FRAGMENT_BIT),
                .module = frag_module,
                .pName = "main",
                .pSpecializationInfo = &spec_info,
            },
        };
        const vertex_input = c.VkPipelineVertexInputStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO),
        };
        const pipeline_infos = [_]c.VkGraphicsPipelineCreateInfo{.{
            .sType = u(c.VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO),
            .pNext = @ptrCast(&rendering_info),
            .stageCount = shader_stages.len,
            .pStages = &shader_stages,
            .pVertexInputState = &vertex_input,
            .pInputAssemblyState = &assembly,
            .pViewportState = &viewport_state,
            .pRasterizationState = &raster_state,
            .pMultisampleState = &multisample_state,
            .pDepthStencilState = &depth_state,
            .pColorBlendState = &blend_state,
            .pDynamicState = &dynamic_state,
            .layout = dev.pipe_layout_mesh,
        }};
        var pipeline: c.VkPipeline = null;
        try check(vk.vkCreateGraphicsPipelines(dev.device, null, 1, &pipeline_infos, null, &pipeline));
        return pipeline;
    }

    fn destroyPipelines(self: *Renderer, pipelines: PipelineSet) void {
        const dev = &self.dev;
        vk.vkDestroyPipeline(dev.device, pipelines.solid, null);
        vk.vkDestroyPipeline(dev.device, pipelines.text, null);
        vk.vkDestroyPipeline(dev.device, pipelines.image, null);
        if (pipelines.mesh != null) vk.vkDestroyPipeline(dev.device, pipelines.mesh, null);
    }

    fn installPipelines(self: *Renderer, replacement: PipelineSet) void {
        const dev = &self.dev;
        const old_solid = dev.pipe_solid;
        const old_text = dev.pipe_text;
        const old_image = dev.pipe_image;
        const old_mesh = dev.pipe_mesh;
        dev.pipe_solid = replacement.solid;
        dev.pipe_text = replacement.text;
        dev.pipe_image = replacement.image;
        dev.pipe_mesh = replacement.mesh;
        if (old_solid != null) vk.vkDestroyPipeline(dev.device, old_solid, null);
        if (old_text != null) vk.vkDestroyPipeline(dev.device, old_text, null);
        if (old_image != null) vk.vkDestroyPipeline(dev.device, old_image, null);
        if (old_mesh != null) vk.vkDestroyPipeline(dev.device, old_mesh, null);
    }

    fn replacePipelines(self: *Renderer, format: c.VkFormat, encoding: OutputEncoding) !void {
        const replacement = try self.createPipelines(format, encoding);
        self.installPipelines(replacement);
    }

    fn createQuadPipeline(
        self: *Renderer,
        vert_module: c.VkShaderModule,
        frag_module: c.VkShaderModule,
        format: c.VkFormat,
        encoding: OutputEncoding,
    ) !c.VkPipeline {
        try validatePipelineFormat(format);
        const dev = &self.dev;
        const vertex_bindings = [_]c.VkVertexInputBindingDescription{.{
            .binding = 0,
            .stride = @sizeOf(batcher.Vertex), // 20: pos f32x2, uv f32x2, color u8x4
            .inputRate = u(c.VK_VERTEX_INPUT_RATE_VERTEX),
        }};
        const vertex_attributes = [_]c.VkVertexInputAttributeDescription{
            .{ .location = 0, .binding = 0, .format = u(c.VK_FORMAT_R32G32_SFLOAT), .offset = 0 },
            .{ .location = 1, .binding = 0, .format = u(c.VK_FORMAT_R32G32_SFLOAT), .offset = 8 },
            .{ .location = 2, .binding = 0, .format = u(c.VK_FORMAT_R8G8B8A8_UNORM), .offset = 16 },
        };
        const assembly = c.VkPipelineInputAssemblyStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO),
            .topology = u(c.VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST),
        };
        // Dynamic viewport/scissor; the pointers are dummies the spec
        // ignores when the states are dynamic.
        const dummy_viewport = [_]c.VkViewport{.{}};
        const dummy_scissor = [_]c.VkRect2D{.{}};
        const viewport_state = c.VkPipelineViewportStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO),
            .viewportCount = 1,
            .pViewports = &dummy_viewport,
            .scissorCount = 1,
            .pScissors = &dummy_scissor,
        };
        const raster_state = c.VkPipelineRasterizationStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO),
            .polygonMode = u(c.VK_POLYGON_MODE_FILL),
            // y-down pixel coords + NDC flip in the push constant (see
            // shaders/quad.vert): winding is CW on screen, cull nothing.
            .cullMode = 0,
            .frontFace = u(c.VK_FRONT_FACE_COUNTER_CLOCKWISE),
            .lineWidth = 1.0,
        };
        const multisample_state = c.VkPipelineMultisampleStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO),
            .rasterizationSamples = u(c.VK_SAMPLE_COUNT_1_BIT),
        };
        // Premultiplied-by-coverage alpha: SRC_ALPHA / ONE_MINUS_SRC_ALPHA on
        // both color and alpha, on both pipelines.
        const blend_attachment = c.VkPipelineColorBlendAttachmentState{
            .blendEnable = c.VK_TRUE,
            .srcColorBlendFactor = u(c.VK_BLEND_FACTOR_SRC_ALPHA),
            .dstColorBlendFactor = u(c.VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA),
            .colorBlendOp = u(c.VK_BLEND_OP_ADD),
            .srcAlphaBlendFactor = u(c.VK_BLEND_FACTOR_SRC_ALPHA),
            .dstAlphaBlendFactor = u(c.VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA),
            .alphaBlendOp = u(c.VK_BLEND_OP_ADD),
            .colorWriteMask = u(
                c.VK_COLOR_COMPONENT_R_BIT | c.VK_COLOR_COMPONENT_G_BIT |
                    c.VK_COLOR_COMPONENT_B_BIT | c.VK_COLOR_COMPONENT_A_BIT,
            ),
        };
        const blend_state = c.VkPipelineColorBlendStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO),
            .attachmentCount = 1,
            .pAttachments = one(c.VkPipelineColorBlendAttachmentState, blend_attachment),
        };
        const dynamic_states = [_]c.VkDynamicState{
            u(c.VK_DYNAMIC_STATE_VIEWPORT),
            u(c.VK_DYNAMIC_STATE_SCISSOR),
        };
        const dynamic_state = c.VkPipelineDynamicStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO),
            .dynamicStateCount = dynamic_states.len,
            .pDynamicStates = &dynamic_states,
        };
        // Dynamic rendering: the pipeline must know its color format.
        const rendering_info = c.VkPipelineRenderingCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO),
            .colorAttachmentCount = 1,
            .pColorAttachmentFormats = &format,
        };
        // constant_id 0 in both fragment shaders: 0 = passthrough (the
        // attachment encodes), 1 = apply the sRGB OETF here. Specializing
        // rather than branching keeps the encode out of the inner loop.
        const encode_value: u32 = @backingInt(encoding);
        const spec_entries = [_]c.VkSpecializationMapEntry{.{
            .constantID = 0,
            .offset = 0,
            .size = @sizeOf(u32),
        }};
        const spec_info = c.VkSpecializationInfo{
            .mapEntryCount = spec_entries.len,
            .pMapEntries = &spec_entries,
            .dataSize = @sizeOf(u32),
            .pData = @ptrCast(&encode_value),
        };
        const shader_stages = [_]c.VkPipelineShaderStageCreateInfo{
            .{
                .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO),
                .stage = u(c.VK_SHADER_STAGE_VERTEX_BIT),
                .module = vert_module,
                .pName = "main",
            },
            .{
                .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO),
                .stage = u(c.VK_SHADER_STAGE_FRAGMENT_BIT),
                .module = frag_module,
                .pName = "main",
                .pSpecializationInfo = &spec_info,
            },
        };
        const vertex_input = c.VkPipelineVertexInputStateCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO),
            .vertexBindingDescriptionCount = vertex_bindings.len,
            .pVertexBindingDescriptions = &vertex_bindings,
            .vertexAttributeDescriptionCount = vertex_attributes.len,
            .pVertexAttributeDescriptions = &vertex_attributes,
        };
        const pipeline_infos = [_]c.VkGraphicsPipelineCreateInfo{.{
            .sType = u(c.VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO),
            .pNext = @ptrCast(&rendering_info),
            .stageCount = 2,
            .pStages = &shader_stages,
            .pVertexInputState = &vertex_input,
            .pInputAssemblyState = &assembly,
            .pViewportState = &viewport_state,
            .pRasterizationState = &raster_state,
            .pMultisampleState = &multisample_state,
            .pDepthStencilState = null, // no depth in v1 (decision #4)
            .pColorBlendState = &blend_state,
            .pDynamicState = &dynamic_state,
            .layout = dev.pipe_layout,
        }};
        var pipeline: c.VkPipeline = null;
        try check(vk.vkCreateGraphicsPipelines(dev.device, null, 1, &pipeline_infos, null, &pipeline));
        return pipeline;
    }

    // ------------------------------------------------------------------ //
    // Swapchain
    // ------------------------------------------------------------------ //

    fn windowPixelExtent(self: *Renderer) c.VkExtent2D {
        var w: c_int = 0;
        var h: c_int = 0;
        if (!sdl.SDL_GetWindowSizeInPixels(@ptrCast(self.sdl_window), &w, &h) or w <= 0 or h <= 0) {
            // Minimized window: keep a minimal swapchain alive.
            return .{ .width = 1, .height = 1 };
        }
        return .{ .width = @intCast(w), .height = @intCast(h) };
    }

    fn createSwapchain(self: *Renderer) !void {
        const dev = &self.dev;

        var caps: c.VkSurfaceCapabilitiesKHR = undefined;
        try check(vk.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(self.physical_device, self.surface, &caps));
        if ((caps.supportedUsageFlags & @as(c.VkImageUsageFlags, @intCast(c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT))) == 0)
            return error.SwapchainUsageUnsupported;
        if ((caps.supportedCompositeAlpha & @as(c.VkCompositeAlphaFlagsKHR, @intCast(c.VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR))) == 0)
            return error.SwapchainCompositeAlphaUnsupported;
        const capture_usage = @as(c.VkImageUsageFlags, @intCast(c.VK_IMAGE_USAGE_TRANSFER_SRC_BIT));
        dev.capture_supported = (caps.supportedUsageFlags & capture_usage) != 0;

        var format_count: u32 = 0;
        try check(vk.vkGetPhysicalDeviceSurfaceFormatsKHR(self.physical_device, self.surface, &format_count, null));
        var formats: [64]c.VkSurfaceFormatKHR = undefined;
        if (format_count > formats.len) format_count = formats.len;
        try check(vk.vkGetPhysicalDeviceSurfaceFormatsKHR(self.physical_device, self.surface, &format_count, &formats));
        const output = pickOutputFormat(formats[0..format_count], self.options.hdr) orelse
            return error.SurfaceFormatUnsupported;
        // `--hdr on` is a hard requirement: a verification run must never
        // report success while quietly presenting SDR.
        if (self.options.hdr == .on and !output.hdr) return error.HdrColorSpaceUnsupported;
        try validatePipelineFormat(output.format);
        const luminance_scale = outputLuminanceScale(output.hdr, self.options.sdr_white_nits);

        var mode_count: u32 = 0;
        try check(vk.vkGetPhysicalDeviceSurfacePresentModesKHR(self.physical_device, self.surface, &mode_count, null));
        var modes: [16]c.VkPresentModeKHR = undefined;
        if (mode_count > modes.len) mode_count = modes.len;
        try check(vk.vkGetPhysicalDeviceSurfacePresentModesKHR(self.physical_device, self.surface, &mode_count, &modes));
        const present_mode = pickPresentMode(modes[0..mode_count]) orelse
            return error.SurfacePresentModeUnsupported;
        const extent = pickSwapExtent(caps, self.windowPixelExtent());

        var image_count: u32 = @max(3, caps.minImageCount);
        if (caps.maxImageCount != 0 and image_count > caps.maxImageCount)
            image_count = caps.maxImageCount;

        // Cross-queue-family swapchain images need CONCURRENT sharing when
        // graphics and present live in different families.
        const family_indices = [_]u32{ dev.graphics_family, dev.present_family };
        const concurrent = dev.graphics_family != dev.present_family;

        // A changed format needs a complete candidate pair before the active
        // pipelines are touched. If later swapchain creation fails, these
        // candidates are destroyed while the old pipeline pair remains owned
        // by the device for a subsequent retry.
        const has_pipelines = dev.pipe_solid != null or dev.pipe_text != null;
        var replacement: ?PipelineSet = null;
        if (pipelineReplacementRequired(
            has_pipelines,
            dev.format,
            dev.output.encoding,
            output.format,
            output.encoding,
        )) replacement = try self.createPipelines(output.format, output.encoding);
        errdefer if (replacement) |pipelines| self.destroyPipelines(pipelines);

        // Keep the existing destroy-then-create policy: a surface cannot have
        // two non-retired swapchains, and oldSwapchain remains null.
        self.destroySwapchainObjects();
        var new_swapchain: c.VkSwapchainKHR = null;
        try check(vk.vkCreateSwapchainKHR(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR),
            .surface = self.surface,
            .minImageCount = image_count,
            .imageFormat = output.format,
            .imageColorSpace = output.color_space,
            .imageExtent = extent,
            .imageArrayLayers = 1,
            .imageUsage = u(c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT) |
                (if (dev.capture_supported) u(c.VK_IMAGE_USAGE_TRANSFER_SRC_BIT) else 0),
            .imageSharingMode = if (concurrent) u(c.VK_SHARING_MODE_CONCURRENT) else u(c.VK_SHARING_MODE_EXCLUSIVE),
            .queueFamilyIndexCount = if (concurrent) 2 else 0,
            .pQueueFamilyIndices = if (concurrent) @as([*c]const u32, &family_indices) else null,
            .preTransform = caps.currentTransform,
            .compositeAlpha = u(c.VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR),
            .presentMode = present_mode,
            .clipped = c.VK_TRUE,
            .oldSwapchain = null,
        }, null, &new_swapchain));
        errdefer vk.vkDestroySwapchainKHR(dev.device, new_swapchain, null);
        setName(dev.device, c.VK_OBJECT_TYPE_SWAPCHAIN_KHR, new_swapchain, "nitro swapchain", self.dbg_set_name);

        var got: u32 = 0;
        try check(vk.vkGetSwapchainImagesKHR(dev.device, new_swapchain, &got, null));
        const images = try self.gpa.alloc(c.VkImage, got);
        errdefer self.gpa.free(images);
        const views = try self.gpa.alloc(c.VkImageView, got);
        errdefer self.gpa.free(views);
        const present_ready = try self.gpa.alloc(c.VkSemaphore, got);
        errdefer self.gpa.free(present_ready);
        try check(vk.vkGetSwapchainImagesKHR(dev.device, new_swapchain, &got, images.ptr));

        var views_created: usize = 0;
        errdefer for (views[0..views_created]) |view|
            vk.vkDestroyImageView(dev.device, view, null);
        for (images[0..got], 0..) |image, i| {
            try check(vk.vkCreateImageView(dev.device, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO),
                .image = image,
                .viewType = u(c.VK_IMAGE_VIEW_TYPE_2D),
                .format = output.format,
                .subresourceRange = .{
                    .aspectMask = u(c.VK_IMAGE_ASPECT_COLOR_BIT),
                    .levelCount = 1,
                    .layerCount = 1,
                },
            }, null, &views[i]));
            views_created += 1;
        }

        var semaphores_created: usize = 0;
        errdefer for (present_ready[0..semaphores_created]) |semaphore|
            vk.vkDestroySemaphore(dev.device, semaphore, null);
        for (present_ready[0..got]) |*semaphore| {
            try check(vk.vkCreateSemaphore(
                dev.device,
                &.{ .sType = u(c.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO) },
                null,
                semaphore,
            ));
            semaphores_created += 1;
        }

        // Depth attachments are extent-scoped like the swapchain images, and
        // per frame slot: two frames in flight must not write one depth image.
        var depth_created: usize = 0;
        errdefer for (dev.depth[0..depth_created]) |slot| {
            if (slot) |image| dev.allocator.freeImage(image);
        };
        if (self.options.depth) {
            for (&dev.depth) |*slot| {
                slot.* = try dev.allocator.allocImage(
                    extent.width,
                    extent.height,
                    dev.depth_format,
                    u(c.VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT),
                    u(c.VK_IMAGE_ASPECT_DEPTH_BIT),
                );
                depth_created += 1;
            }
        }

        // Commit is non-fallible: after this point the device owns every new
        // handle and both pipelines, when replaced, target the new format.
        dev.swapchain = new_swapchain;
        dev.format = output.format;
        dev.output = output;
        dev.luminance_scale = luminance_scale;
        dev.present_mode = present_mode;
        dev.extent = extent;
        dev.images = images;
        dev.views = views;
        dev.present_ready = present_ready;
        if (replacement) |pipelines| self.installPipelines(pipelines);
        // Metadata is per-swapchain: every rebuild (resize, device loss)
        // re-declares the mastering volume.
        self.applyHdrMetadata();
    }

    /// Declare the mastering-display volume for an HDR swapchain. The UI is
    /// authored with sRGB/BT.709 primaries at D65, and the brightest signal it
    /// can emit is SDR white at the configured level — reporting a peak we
    /// cannot actually produce would invite the display to tone-map against a
    /// volume that does not exist.
    fn applyHdrMetadata(self: *Renderer) void {
        const dev = &self.dev;
        dev.hdr_metadata_set = false;
        if (!dev.output.hdr) return;
        const f = self.set_hdr_metadata orelse return;
        const peak = self.options.sdr_white_nits;
        const metadata = c.VkHdrMetadataEXT{
            .sType = u(c.VK_STRUCTURE_TYPE_HDR_METADATA_EXT),
            .displayPrimaryRed = .{ .x = 0.640, .y = 0.330 },
            .displayPrimaryGreen = .{ .x = 0.300, .y = 0.600 },
            .displayPrimaryBlue = .{ .x = 0.150, .y = 0.060 },
            .whitePoint = .{ .x = 0.3127, .y = 0.3290 },
            .maxLuminance = peak,
            .minLuminance = 0.0001,
            .maxContentLightLevel = peak,
            // Flat UI, mostly dark ground: the frame average sits far below
            // the peak. Half of SDR white is a deliberately conservative,
            // non-fabricated stand-in for a measured histogram.
            .maxFrameAverageLightLevel = peak * 0.5,
        };
        f(dev.device, 1, one(c.VkSwapchainKHR, dev.swapchain), one(c.VkHdrMetadataEXT, metadata));
        dev.hdr_metadata_set = true;
    }

    fn destroySwapchainObjects(self: *Renderer) void {
        const dev = &self.dev;
        if (dev.device == null) return;
        for (dev.present_ready) |semaphore|
            vk.vkDestroySemaphore(dev.device, semaphore, null);
        for (dev.views) |v| vk.vkDestroyImageView(dev.device, v, null);
        for (&dev.depth) |*slot| {
            if (slot.*) |image| dev.allocator.freeImage(image);
            slot.* = null;
        }
        if (dev.swapchain != null) vk.vkDestroySwapchainKHR(dev.device, dev.swapchain, null);
        if (dev.present_ready.len > 0) self.gpa.free(dev.present_ready);
        if (dev.views.len > 0) self.gpa.free(dev.views);
        if (dev.images.len > 0) self.gpa.free(dev.images);
        dev.present_ready = &.{};
        dev.views = &.{};
        dev.images = &.{};
        dev.swapchain = null;
    }

    fn recreateSwapchain(self: *Renderer) !void {
        _ = vk.vkDeviceWaitIdle(self.dev.device);
        try self.createSwapchain();
    }
};

// ---------------------------------------------------------------------------
// Small free helpers used by Renderer internals
// ---------------------------------------------------------------------------

/// Explicit swapchain image transition. Swapchain images configure
/// graphics/present sharing at creation.
fn imgBarrier(
    cmd: c.VkCommandBuffer,
    image: c.VkImage,
    old_layout: c.VkImageLayout,
    new_layout: c.VkImageLayout,
    src_stage: c.VkPipelineStageFlags,
    src_access: c.VkAccessFlags,
    dst_stage: c.VkPipelineStageFlags,
    dst_access: c.VkAccessFlags,
    aspect: c.VkImageAspectFlags,
) void {
    const image_barriers = [_]c.VkImageMemoryBarrier{.{
        .sType = u(c.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER),
        .srcAccessMask = src_access,
        .dstAccessMask = dst_access,
        .oldLayout = old_layout,
        .newLayout = new_layout,
        .srcQueueFamilyIndex = c.VK_QUEUE_FAMILY_IGNORED,
        .dstQueueFamilyIndex = c.VK_QUEUE_FAMILY_IGNORED,
        .image = image,
        .subresourceRange = .{
            .aspectMask = aspect,
            .levelCount = 1,
            .layerCount = 1,
        },
    }};
    vk.vkCmdPipelineBarrier(cmd, src_stage, dst_stage, 0, 0, null, 0, null, 1, &image_barriers);
}

fn createShaderModule(device: c.VkDevice, comptime spv: anytype) !c.VkShaderModule {
    // `spv` is one of the align(4) embedded globals; SPIR-V is u32 words.
    const create_info = c.VkShaderModuleCreateInfo{
        .sType = u(c.VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO),
        .codeSize = spv.len,
        .pCode = @ptrCast(@alignCast(spv)),
    };
    var module: c.VkShaderModule = null;
    try check(vk.vkCreateShaderModule(device, &create_info, null, &module));
    return module;
}

/// Names a Vulkan object via VK_EXT_debug_utils (debug builds only — the
/// extension is always requested there). RenderDoc shows these names.
fn setName(
    device: c.VkDevice,
    comptime object_type: c_int,
    handle: anytype,
    comptime label: []const u8,
    set_name: c.PFN_vkSetDebugUtilsObjectNameEXT,
) void {
    if (!debug_build) return;
    const f = set_name orelse return;
    const info = c.VkDebugUtilsObjectNameInfoEXT{
        .sType = u(c.VK_STRUCTURE_TYPE_DEBUG_UTILS_OBJECT_NAME_INFO_EXT),
        .objectType = u(object_type),
        .objectHandle = @intCast(@intFromPtr(handle)),
        .pObjectName = label.ptr,
    };
    _ = f(device, &info);
}

// ---------------------------------------------------------------------------
// Tests — no window, no Vulkan device: pure mapping/layout checks only.
// ---------------------------------------------------------------------------

const testing = std.testing;
test "Vulkan 1.3 dynamic rendering eligibility requires both conditions" {
    const api_1_2: u32 = (1 << 22) | (2 << 12);
    const api_1_3: u32 = (1 << 22) | (3 << 12);
    const api_2_0: u32 = 2 << 22;
    try testing.expect(!supportsCoreDynamicRendering(api_1_2, c.VK_TRUE));
    try testing.expect(!supportsCoreDynamicRendering(api_1_3, c.VK_FALSE));
    try testing.expect(supportsCoreDynamicRendering(api_1_3, c.VK_TRUE));
    try testing.expect(supportsCoreDynamicRendering(api_2_0, c.VK_TRUE));
}

test "pipeline format guard and replacement decision" {
    const undefined_format: c.VkFormat = u(c.VK_FORMAT_UNDEFINED);
    const bgra: c.VkFormat = u(c.VK_FORMAT_B8G8R8A8_UNORM);
    const rgba: c.VkFormat = u(c.VK_FORMAT_R8G8B8A8_UNORM);

    try testing.expectError(error.PipelineFormatUndefined, validatePipelineFormat(undefined_format));
    try validatePipelineFormat(bgra);
    try testing.expect(!pipelineReplacementRequired(false, undefined_format, .passthrough, bgra, .passthrough));
    try testing.expect(!pipelineReplacementRequired(true, bgra, .passthrough, bgra, .passthrough));
    try testing.expect(pipelineReplacementRequired(true, bgra, .passthrough, rgba, .passthrough));
    // The fragment stages are specialized on the encoding too, so switching
    // who applies the transfer function invalidates them at the same format.
    try testing.expect(pipelineReplacementRequired(true, bgra, .passthrough, bgra, .srgb_encode));
    try testing.expect(pipelineReplacementRequired(true, bgra, .srgb_encode, bgra, .passthrough));
}

test "frozen Vertex layout: 20 bytes, pos/uv/color at 0/8/16" {
    try testing.expectEqual(@as(usize, 20), @sizeOf(batcher.Vertex));
    try testing.expectEqual(@as(usize, 0), @offsetOf(batcher.Vertex, "pos"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(batcher.Vertex, "uv"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(batcher.Vertex, "color"));
}

test "embedded SPIR-V blobs start with the SPIR-V magic and are word-aligned" {
    const magic: u32 = 0x07230203; // 0x03 0x02 0x23 0x07 little-endian
    inline for (.{ Renderer.quad_vert_spv, Renderer.quad_solid_frag_spv, Renderer.quad_text_frag_spv }) |spv| {
        try testing.expect(spv.len % 4 == 0);
        try testing.expectEqual(magic, std.mem.readInt(u32, spv[0..4], .little));
    }
}

test "pickOutputFormat prefers hardware-encoding SDR attachments" {
    const bgra_unorm: c.VkFormat = u(c.VK_FORMAT_B8G8R8A8_UNORM);
    const rgba_unorm: c.VkFormat = u(c.VK_FORMAT_R8G8B8A8_UNORM);
    const bgra_srgb: c.VkFormat = u(c.VK_FORMAT_B8G8R8A8_SRGB);
    const rgba_srgb: c.VkFormat = u(c.VK_FORMAT_R8G8B8A8_SRGB);
    const srgb: c.VkColorSpaceKHR = u(c.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR);
    const other_fmt: c.VkFormat = u(c.VK_FORMAT_A2R10G10B10_UNORM_PACK32);
    const mk = struct {
        fn f(format: c_uint, color: c_uint) c.VkSurfaceFormatKHR {
            return .{ .format = format, .colorSpace = color };
        }
    }.f;

    try testing.expectEqual(@as(?Output, null), pickOutputFormat(&.{}, .off));

    // An _SRGB attachment wins: the hardware applies the OETF, which is what
    // makes the alpha blend a linear-light composite.
    const list = [_]c.VkSurfaceFormatKHR{
        mk(other_fmt, srgb),
        mk(rgba_unorm, srgb),
        mk(bgra_unorm, srgb),
        mk(bgra_srgb, srgb), // preferred
    };
    const picked = pickOutputFormat(&list, .off).?;
    try testing.expectEqual(bgra_srgb, picked.format);
    try testing.expectEqual(srgb, picked.color_space);
    try testing.expectEqual(OutputEncoding.passthrough, picked.encoding);
    try testing.expect(!picked.hdr);

    // BGRA before RGBA at equal capability.
    const list2 = [_]c.VkSurfaceFormatKHR{ mk(rgba_srgb, srgb), mk(bgra_srgb, srgb) };
    try testing.expectEqual(bgra_srgb, pickOutputFormat(&list2, .off).?.format);

    // Without any _SRGB format, the legacy UNORM pair still works — but the
    // shader must encode, which is exactly the pre-HDR behaviour.
    const list3 = [_]c.VkSurfaceFormatKHR{ mk(other_fmt, srgb), mk(rgba_unorm, srgb) };
    const legacy = pickOutputFormat(&list3, .off).?;
    try testing.expectEqual(rgba_unorm, legacy.format);
    try testing.expectEqual(OutputEncoding.srgb_encode, legacy.encoding);

    // Last resort: the driver's first entry, with the encoding inferred from
    // whether that format carries a transfer function of its own.
    const list4 = [_]c.VkSurfaceFormatKHR{mk(other_fmt, srgb)};
    const fallback = pickOutputFormat(&list4, .off).?;
    try testing.expectEqual(other_fmt, fallback.format);
    try testing.expectEqual(OutputEncoding.srgb_encode, fallback.encoding);
    try testing.expect(!fallback.hdr);
}

test "pickOutputFormat takes scRGB only when HDR is requested and offered" {
    const bgra_srgb: c.VkFormat = u(c.VK_FORMAT_B8G8R8A8_SRGB);
    const rgba16f: c.VkFormat = u(c.VK_FORMAT_R16G16B16A16_SFLOAT);
    const a2b10: c.VkFormat = u(c.VK_FORMAT_A2B10G10R10_UNORM_PACK32);
    const srgb: c.VkColorSpaceKHR = u(c.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR);
    const scrgb: c.VkColorSpaceKHR = u(c.VK_COLOR_SPACE_EXTENDED_SRGB_LINEAR_EXT);
    const pq: c.VkColorSpaceKHR = u(c.VK_COLOR_SPACE_HDR10_ST2084_EXT);
    const mk = struct {
        fn f(format: c_uint, color: c_uint) c.VkSurfaceFormatKHR {
            return .{ .format = format, .colorSpace = color };
        }
    }.f;

    const hdr_surface = [_]c.VkSurfaceFormatKHR{
        mk(bgra_srgb, srgb),
        mk(a2b10, pq),
        mk(rgba16f, scrgb),
    };

    // Not requested: HDR is never taken by accident.
    const sdr = pickOutputFormat(&hdr_surface, .off).?;
    try testing.expectEqual(bgra_srgb, sdr.format);
    try testing.expect(!sdr.hdr);

    for ([_]HdrRequest{ .auto, .on }) |request| {
        const hdr = pickOutputFormat(&hdr_surface, request).?;
        try testing.expectEqual(rgba16f, hdr.format);
        try testing.expectEqual(scrgb, hdr.color_space);
        // scRGB stores linear light, so nothing re-encodes it.
        try testing.expectEqual(OutputEncoding.passthrough, hdr.encoding);
        try testing.expect(hdr.hdr);
    }

    // HDR10/PQ alone is NOT accepted as HDR: hardware blending would run in
    // PQ-encoded space. Requesting HDR on such a surface yields SDR, and the
    // caller turns that into a hard error for `--hdr on`.
    const pq_only = [_]c.VkSurfaceFormatKHR{ mk(bgra_srgb, srgb), mk(a2b10, pq) };
    const degraded = pickOutputFormat(&pq_only, .on).?;
    try testing.expect(!degraded.hdr);
    try testing.expectEqual(bgra_srgb, degraded.format);
}

test "luminance scale places SDR white at the requested display level" {
    // SDR never rescales: its attachment already defines the range.
    try testing.expectEqual(@as(f32, 1.0), outputLuminanceScale(false, 203));
    try testing.expectEqual(@as(f32, 1.0), outputLuminanceScale(false, 1000));
    // scRGB unity is 80 nits, so 203-nit UI white is signal 2.5375.
    try testing.expectEqual(@as(f32, 2.5375), outputLuminanceScale(true, 203));
    try testing.expectEqual(@as(f32, 1.0), outputLuminanceScale(true, 80));
    // Above scRGB unity is the point: this is signal beyond the SDR reference.
    try testing.expect(outputLuminanceScale(true, 400) > 1.0);
    // Nonsense never silently darkens the UI to nothing.
    try testing.expectEqual(@as(f32, 1.0), outputLuminanceScale(true, 0));
    try testing.expectEqual(@as(f32, 1.0), outputLuminanceScale(true, -5));
    try testing.expectEqual(@as(f32, 1.0), outputLuminanceScale(true, std.math.nan(f32)));
}

test "sRGB EOTF matches the GLSL in quad.vert at the segment boundary" {
    try testing.expectEqual(@as(f32, 0.0), srgbToLinear(0.0));
    try testing.expectEqual(@as(f32, 1.0), srgbToLinear(1.0));
    // Linear segment below the 0.04045 knee.
    try testing.expectApproxEqAbs(@as(f32, 0.04045 / 12.92), srgbToLinear(0.04045), 1e-7);
    // The two segments meet: no step at the knee.
    try testing.expectApproxEqAbs(srgbToLinear(0.04045), srgbToLinear(0.0404501), 1e-6);
    // Mid grey is the familiar ~0.2140 (sRGB 0.5), not 0.5.
    try testing.expectApproxEqAbs(@as(f32, 0.21404), srgbToLinear(0.5), 1e-5);
    // The editor ground: 0.07 encoded is far darker in linear light.
    try testing.expectApproxEqAbs(@as(f32, 0.005981), srgbToLinear(0.07), 1e-5);
    // Out-of-range and non-finite inputs clamp rather than produce NaN.
    try testing.expectEqual(@as(f32, 0.0), srgbToLinear(-1.0));
    try testing.expectEqual(@as(f32, 1.0), srgbToLinear(2.0));
    try testing.expectEqual(@as(f32, 0.0), srgbToLinear(std.math.nan(f32)));
}

test "clear colour follows the attachment, not the authored encoding" {
    const authored = [4]f32{ 0.07, 0.07, 0.09, 1.0 };

    // Manual-encode attachment is written raw: the authored value passes
    // through untouched, preserving the pre-HDR appearance exactly.
    try testing.expectEqual(authored, clearColorFor(authored, .srgb_encode, 1.0));

    // A passthrough SDR attachment applies the OETF itself, so it must be
    // handed linear light — otherwise the ground washes out badly.
    const sdr = clearColorFor(authored, .passthrough, 1.0);
    try testing.expectApproxEqAbs(srgbToLinear(0.07), sdr[0], 1e-7);
    try testing.expectApproxEqAbs(srgbToLinear(0.09), sdr[2], 1e-7);
    try testing.expectEqual(@as(f32, 1.0), sdr[3]);
    try testing.expect(sdr[0] < authored[0]);

    // HDR scales linear light; alpha is never a colour and never scales.
    const hdr = clearColorFor(authored, .passthrough, 2.5375);
    try testing.expectApproxEqAbs(sdr[0] * 2.5375, hdr[0], 1e-7);
    try testing.expectEqual(@as(f32, 1.0), hdr[3]);
}

test "push constants keep the screen transform and carry the luminance scale" {
    // Screen transform, output scale, then the bindless address table. The
    // range the pipeline layout declares must cover all of it or neither the
    // scale nor a resource pointer reaches the shader.
    try testing.expectEqual(@as(usize, 64), @sizeOf(PushConstants));
    try testing.expectEqual(@as(usize, 0), @offsetOf(PushConstants, "screen"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(PushConstants, "output"));
    try testing.expectEqual(@as(usize, 32), @offsetOf(PushConstants, "resources"));
    // Vulkan guarantees only 128 bytes of push constant space; the whole
    // resource table has to keep fitting inside that floor.
    try testing.expect(@sizeOf(PushConstants) <= 128);

    const table: Resources = .{ .outlines = 0x1000, .jobs = 0x2000, .prepared = 0x3000 };
    const pc = pushConstantsFor(800, 600, 2.5375, 0.5, table);
    try testing.expectEqual(screenPushConstant(800, 600), pc.screen);
    try testing.expectEqual(@as(f32, 2.5375), pc.output[0]);
    try testing.expectEqual(@as(f32, 0.5), pc.output[1]);
    try testing.expectEqual(table, pc.resources);
    try testing.expectEqual(@as(f32, 1.0), pushConstantsFor(800, 600, 1.0, 0, .{}).output[0]);
    // An unpopulated table is all-zero, never a stale address.
    try testing.expectEqual(Resources{}, pushConstantsFor(800, 600, 1.0, 0, .{}).resources);

    // The dial is clamped at the boundary, so a bad option cannot reach the
    // shader as a negative blend or a NaN.
    try testing.expectEqual(@as(f32, 0), pushConstantsFor(800, 600, 1, -3, .{}).output[1]);
    try testing.expectEqual(@as(f32, 1), pushConstantsFor(800, 600, 1, 9, .{}).output[1]);
    try testing.expectEqual(@as(f32, 0), clampSharpen(std.math.nan(f32)));
    // The default is a correction toward a hinted renderer's fringe balance,
    // not an override of the geometry: exact area must still be recognisable
    // in what ships.
    try testing.expect(default_text_sharpen > 0 and default_text_sharpen <= 0.5);
}

test "the bindless address table is four 8-byte pointers at 32/40/48/56" {
    try testing.expectEqual(@as(usize, 32), @sizeOf(Resources));
    try testing.expectEqual(@as(usize, 8), @alignOf(Resources));
    const base = @offsetOf(PushConstants, "resources");
    try testing.expectEqual(@as(usize, 32), base + @offsetOf(Resources, "outlines"));
    try testing.expectEqual(@as(usize, 40), base + @offsetOf(Resources, "jobs"));
    try testing.expectEqual(@as(usize, 48), base + @offsetOf(Resources, "prepared"));
    try testing.expectEqual(@as(usize, 56), base + @offsetOf(Resources, "pixels"));
}

/// Push-constant member offsets read straight out of a SPIR-V module, in
/// member order. Small fixed capacity: the block is a handful of members and
/// a shader that outgrows it should fail this test loudly.
const SpvPush = struct {
    offsets: [8]u32 = @splat(0),
    len: usize = 0,

    fn slice(self: *const SpvPush) []const u32 {
        return self.offsets[0..self.len];
    }
};

fn spvWord(spv: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, spv[index * 4 ..][0..4], .little);
}

/// Walks a SPIR-V module for the block behind its PushConstant variable and
/// reports that block's member offsets. This is the entire CPU↔shader
/// contract of the bindless path: an address written at the wrong offset is
/// read as a wild pointer, which no compiler on either side would catch.
fn spvPushConstantOffsets(spv: []const u8) SpvPush {
    const op_member_decorate = 72;
    const op_type_pointer = 32;
    const op_variable = 59;
    const decoration_offset = 35;
    const storage_push_constant = 9;

    var found: SpvPush = .{};
    const words = spv.len / 4;
    if (words < 5) return found;
    const bound = spvWord(spv, 3);
    if (bound == 0 or bound > 1024) return found;

    // Pass 1: the PushConstant variable's pointee struct id.
    var pointee: [1024]u32 = @splat(0);
    var block_id: u32 = 0;
    var i: usize = 5;
    while (i < words) {
        const count = spvWord(spv, i) >> 16;
        const opcode = spvWord(spv, i) & 0xffff;
        if (count == 0 or i + count > words) break;
        if (opcode == op_type_pointer and count >= 4 and
            spvWord(spv, i + 2) == storage_push_constant and
            spvWord(spv, i + 1) < pointee.len)
        {
            pointee[spvWord(spv, i + 1)] = spvWord(spv, i + 3);
        }
        if (opcode == op_variable and count >= 4 and
            spvWord(spv, i + 3) == storage_push_constant and
            spvWord(spv, i + 1) < pointee.len)
        {
            block_id = pointee[spvWord(spv, i + 1)];
        }
        i += count;
    }
    if (block_id == 0) return found;

    // Pass 2: that struct's Offset decorations, indexed by member.
    i = 5;
    while (i < words) {
        const count = spvWord(spv, i) >> 16;
        const opcode = spvWord(spv, i) & 0xffff;
        if (count == 0 or i + count > words) break;
        if (opcode == op_member_decorate and count >= 5 and
            spvWord(spv, i + 1) == block_id and
            spvWord(spv, i + 3) == decoration_offset)
        {
            const member = spvWord(spv, i + 2);
            if (member < found.offsets.len) {
                found.offsets[member] = spvWord(spv, i + 4);
                if (member + 1 > found.len) found.len = member + 1;
            }
        }
        i += count;
    }
    return found;
}

test "committed SPIR-V reads the address table at the offsets PushConstants writes" {
    const base = @offsetOf(PushConstants, "resources");
    const screen: u32 = @offsetOf(PushConstants, "screen");
    const output: u32 = @offsetOf(PushConstants, "output");
    const outlines: u32 = @intCast(base + @offsetOf(Resources, "outlines"));
    const jobs: u32 = @intCast(base + @offsetOf(Resources, "jobs"));
    const prepared: u32 = @intCast(base + @offsetOf(Resources, "prepared"));
    const pixels: u32 = @intCast(base + @offsetOf(Resources, "pixels"));
    try testing.expectEqualSlices(u32, &.{ screen, output, pixels }, spvPushConstantOffsets(&Renderer.image_frag_spv).slice());

    // Compute takes the whole table; each graphics stage declares only the
    // members it dereferences, at their explicit offsets in the same block.
    try testing.expectEqualSlices(u32, &.{ outlines, jobs, prepared }, spvPushConstantOffsets(&Renderer.glyph_comp_spv).slice());
    try testing.expectEqualSlices(u32, &.{ screen, output, jobs }, spvPushConstantOffsets(&Renderer.text_vert_spv).slice());
    // The fragment stage reads the output vec4 (for the sharpening dial) and
    // the prepared-curve pointer.
    try testing.expectEqualSlices(u32, &.{ output, prepared }, spvPushConstantOffsets(&Renderer.quad_text_frag_spv).slice());
    // The solid path reads no resource at all — transform and scale only.
    try testing.expectEqualSlices(u32, &.{ screen, output }, spvPushConstantOffsets(&Renderer.quad_vert_spv).slice());
    try testing.expectEqual(@as(usize, 0), spvPushConstantOffsets(&Renderer.quad_solid_frag_spv).len);
}

test "mesh push constants match shaders/mesh.vert and stay a separate block" {
    try testing.expectEqual(@as(usize, 88), @sizeOf(MeshPushConstants));
    try testing.expectEqual(@as(usize, 0), @offsetOf(MeshPushConstants, "view_projection"));
    try testing.expectEqual(@as(usize, 64), @offsetOf(MeshPushConstants, "params"));
    try testing.expectEqual(@as(usize, 80), @offsetOf(MeshPushConstants, "vertices"));
    try testing.expect(@sizeOf(MeshPushConstants) <= 128);
    // Splitting the passes is what keeps both blocks clear of the floor: one
    // combined block would be 56 + 72 = 128 bytes, the entire guarantee.
    try testing.expect(@sizeOf(PushConstants) + @sizeOf(MeshPushConstants) > 128);

    const offsets = spvPushConstantOffsets(&Renderer.mesh_vert_spv);
    try testing.expectEqualSlices(u32, &.{ 0, 64, 80 }, offsets.slice());
    // mesh.frag reads no push constants: the shaded colour is interpolated.
    try testing.expectEqual(@as(usize, 0), spvPushConstantOffsets(&Renderer.mesh_frag_spv).len);

    const scene: Scene = .{ .view_projection = .identity, .light = .{ 1, 2, 3 } };
    const pc = meshPushConstantsFor(scene, 2.5375, 0xdead_beef);
    try testing.expectEqual(@as(f32, 2.5375), pc.params[0]);
    try testing.expectEqual([3]f32{ 1, 2, 3 }, pc.params[1..4].*);
    try testing.expectEqual(@as(u64, 0xdead_beef), pc.vertices);
    try testing.expectEqual(@as(f32, 1), pc.view_projection.at(0, 0));
}

test "pickDepthFormat prefers float depth and degrades in a fixed order" {
    const d32: c.VkFormat = u(c.VK_FORMAT_D32_SFLOAT);
    const d24: c.VkFormat = u(c.VK_FORMAT_X8_D24_UNORM_PACK32);
    const d16: c.VkFormat = u(c.VK_FORMAT_D16_UNORM);
    try testing.expectEqual(d32, pickDepthFormat(.{ true, true, true }).?);
    // Reverse-Z wants the float exponent; an integer format is the fallback,
    // never the preference.
    try testing.expectEqual(d24, pickDepthFormat(.{ false, true, true }).?);
    try testing.expectEqual(d16, pickDepthFormat(.{ false, false, true }).?);
    try testing.expectEqual(@as(?c.VkFormat, null), pickDepthFormat(.{ false, false, false }));
}

test "pickPresentMode prefers MAILBOX, falls back to mandatory FIFO" {
    const mailbox: c.VkPresentModeKHR = u(c.VK_PRESENT_MODE_MAILBOX_KHR);
    const fifo: c.VkPresentModeKHR = u(c.VK_PRESENT_MODE_FIFO_KHR);
    const immediate: c.VkPresentModeKHR = u(c.VK_PRESENT_MODE_IMMEDIATE_KHR);

    try testing.expectEqual(@as(?c.VkPresentModeKHR, null), pickPresentMode(&.{}));
    try testing.expectEqual(mailbox, pickPresentMode(&.{ immediate, mailbox, fifo }).?);
    try testing.expectEqual(fifo, pickPresentMode(&.{immediate}).?);
}

test "pickSwapExtent: concrete current extent wins, sentinel clamps fallback" {
    const caps_concrete = c.VkSurfaceCapabilitiesKHR{
        .currentExtent = .{ .width = 1280, .height = 800 },
    };
    try testing.expectEqual(c.VkExtent2D{ .width = 1280, .height = 800 }, pickSwapExtent(caps_concrete, .{ .width = 10, .height = 10 }));

    const caps_undefined = c.VkSurfaceCapabilitiesKHR{
        .currentExtent = .{ .width = std.math.maxInt(u32), .height = std.math.maxInt(u32) },
        .minImageExtent = .{ .width = 64, .height = 64 },
        .maxImageExtent = .{ .width = 1920, .height = 1080 },
    };
    try testing.expectEqual(
        c.VkExtent2D{ .width = 800, .height = 1080 },
        pickSwapExtent(caps_undefined, .{ .width = 800, .height = 9000 }),
    );
}

test "screenPushConstant and pixelToNdc preserve Vulkan framebuffer y-down coordinates" {
    const w: u32 = 1280;
    const h: u32 = 800;
    const pc = screenPushConstant(w, h);
    try testing.expectApproxEqAbs(@as(f32, 2.0 / 1280.0), pc[0], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 2.0 / 800.0), pc[1], 1e-7);
    try testing.expectEqual(@as(f32, -1.0), pc[2]);
    try testing.expectEqual(@as(f32, -1.0), pc[3]);

    // Vulkan positive-height viewport: NDC -1 is top and +1 is bottom.
    const tl = pixelToNdc(0, 0, w, h);
    try testing.expectApproxEqAbs(@as(f32, -1.0), tl[0], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, -1.0), tl[1], 1e-7);
    const br = pixelToNdc(1280, 800, w, h);
    try testing.expectApproxEqAbs(@as(f32, 1.0), br[0], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 1.0), br[1], 1e-7);
    const mid = pixelToNdc(640, 400, w, h);
    try testing.expectApproxEqAbs(@as(f32, 0.0), mid[0], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 0.0), mid[1], 1e-7);

    // The two helpers must agree with the shader: pos * u_screen.xy + zw.
    const pos = [_]f32{ 317.5, 555.25 };
    const via_pc = [2]f32{ pos[0] * pc[0] + pc[2], pos[1] * pc[1] + pc[3] };
    const direct = pixelToNdc(pos[0], pos[1], w, h);
    try testing.expectEqual(via_pc[0], direct[0]);
    try testing.expectEqual(via_pc[1], direct[1]);
}

test "scissorRect: passthrough inside bounds, clamped outside, y-down unaffected" {
    const extent = c.VkExtent2D{ .width = 1280, .height = 800 };

    const inside = scissorRect(.{ .x = 10, .y = 20, .w = 30, .h = 40 }, extent);
    try testing.expectEqual(@as(i32, 10), inside.offset.x);
    try testing.expectEqual(@as(i32, 20), inside.offset.y);
    try testing.expectEqual(@as(u32, 30), inside.extent.width);
    try testing.expectEqual(@as(u32, 40), inside.extent.height);

    // Negative origin + overflow: clamped to the framebuffer.
    const clamped = scissorRect(.{ .x = -5, .y = -5, .w = 4000, .h = 4000 }, extent);
    try testing.expectEqual(@as(i32, 0), clamped.offset.x);
    try testing.expectEqual(@as(i32, 0), clamped.offset.y);
    try testing.expectEqual(@as(u32, 1280), clamped.extent.width);
    try testing.expectEqual(@as(u32, 800), clamped.extent.height);

    // Fully outside → empty scissor (valid; draws nothing).
    const empty = scissorRect(.{ .x = 2000, .y = 2000, .w = 10, .h = 10 }, extent);
    try testing.expectEqual(@as(u32, 0), empty.extent.width);
}

test "device-loss fault injector arms only on a complete, valid spec" {
    const off = FaultInjector.parse(null, null, null);
    try testing.expect(!off.armed());
    try testing.expectEqual(FaultInjector.disarmed, off.armed_frame);
    try testing.expectEqual(@as(u32, 0), off.remaining);

    // Frame alone is enough: the site defaults, and one injection is armed.
    const default_cfg = FaultInjector.parse("120", null, null);
    try testing.expect(default_cfg.armed());
    try testing.expectEqual(@as(u64, 120), default_cfg.armed_frame);
    try testing.expectEqual(FaultSite.submit, default_cfg.site);
    try testing.expectEqual(@as(u32, 1), default_cfg.remaining);

    // Every documented site name reaches its own tag.
    const specs = [_][]const u8{ "fence", "acquire", "submit", "present" };
    const sites = [_]FaultSite{ .fence, .acquire, .submit, .present };
    for (specs, sites) |spec, want| {
        const cfg = FaultInjector.parse("7", spec, null);
        try testing.expectEqual(want, cfg.site);
        try testing.expectEqual(@as(u64, 7), cfg.armed_frame);
    }

    // Frame 0 — the very first presented frame — is a legal target.
    try testing.expectEqual(@as(u64, 0), FaultInjector.parse("0", "fence", null).armed_frame);
    try testing.expectEqual(@as(u32, 3), FaultInjector.parse("5", "present", "3").remaining);
}

test "a garbage fault spec disarms instead of guessing" {
    try testing.expect(!FaultInjector.parse("banana", "fence", null).armed());
    try testing.expect(!FaultInjector.parse("-1", "fence", null).armed());
    try testing.expect(!FaultInjector.parse("12.5", "fence", null).armed());
    // The disarmed sentinel is not a usable frame number.
    try testing.expect(!FaultInjector.parse("18446744073709551615", "fence", null).armed());
    // A misspelled site must not silently inject at the default site.
    try testing.expect(!FaultInjector.parse("120", "sumbit", null).armed());
    try testing.expect(!FaultInjector.parse("120", "", null).armed());
    // Zero repeats means "no injection", not "one".
    try testing.expect(!FaultInjector.parse("120", "submit", "0").armed());
    try testing.expect(!FaultInjector.parse("120", "submit", "many").armed());
}

test "fault injector fires per repeat, only at the armed site and serial" {
    var fault = FaultInjector.parse("2", "acquire", "2");

    // Wrong serial: nothing fires and no injection is consumed.
    try testing.expect(!fault.fire(.acquire, 1));
    try testing.expect(!fault.fire(.acquire, 3));
    // Right serial, wrong site: the other three sites stay silent.
    try testing.expect(!fault.fire(.fence, 2));
    try testing.expect(!fault.fire(.submit, 2));
    try testing.expect(!fault.fire(.present, 2));
    try testing.expectEqual(@as(u32, 2), fault.remaining);

    // A dropped frame does not advance the serial, so a repeat count fires on
    // consecutive draw attempts; exhaustion disarms permanently.
    try testing.expect(fault.fire(.acquire, 2));
    try testing.expect(fault.fire(.acquire, 2));
    try testing.expect(!fault.fire(.acquire, 2));
    try testing.expect(!fault.armed());
    try testing.expect(!fault.fire(.acquire, 3));
}
