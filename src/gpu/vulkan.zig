//! gpu/vulkan — raw Vulkan 1.3 2D backend (GOAL.md decision #3, Phase 1 item).
//!
//! Instance / device / hand-rolled memory pools / swapchain / two quad
//! pipelines (solid + text) / full sync + recreate machinery. No middleware,
//! no render passes (VK_KHR dynamic rendering, core 1.3), no depth attachment
//! (decision #4: depth is a per-pass toggle added when the 3D view lands —
//! it is a rendering-info attachment, not a rewrite).
//!
//! ---------------------------------------------------------------------------
//! Sync model (GOAL.md risk #5 — documented in-tree, followed everywhere)
//! ---------------------------------------------------------------------------
//! - 2 frames in flight (`frames_in_flight`): the CPU may build frame N while
//!   the GPU still renders frame N-1; never deeper.
//! - Per-frame fence: each frame waits for ITS OWN previous fence before
//!   reusing its command buffer and its persistent-mapped vertex/index
//!   buffers. This is the only CPU block in the steady state; it is measured
//!   as part of `acquire_wait_ns` (see FrameStats below).
//! - Binary semaphores, one acquire/present pair per frame slot:
//!   `vkAcquireNextImageKHR` signals `image_available`; the submit waits on
//!   it at the COLOR_ATTACHMENT_OUTPUT stage (the earliest point the image is
//!   touched) and signals `render_finished`; present waits on that. The
//!   semaphores belong to the frame slot, not the swapchain image, so
//!   swapchain rebuilds never invalidate them.
//! - Image layout is handled BY HAND (dynamic rendering has no render-pass
//!   implicit transitions): acquire (contents discarded) →
//!   COLOR_ATTACHMENT_OPTIMAL → render (loadOp CLEAR, storeOp STORE) →
//!   PRESENT_SRC_KHR. Barriers: COLOR_ATTACHMENT_OUTPUT→COLOR_ATTACHMENT_OUTPUT
//!   before rendering (srcAccess 0 — the acquire semaphore orders it), and
//!   COLOR_ATTACHMENT_OUTPUT (WRITE) → BOTTOM_OF_PIPE (MEMORY_READ) after.
//! - Resize: OUT_OF_DATE at acquire → rebuild inline and re-acquire;
//!   OUT_OF_DATE or SUBOPTIMAL at present → mark dirty, rebuild before the
//!   next acquire. A resize is allowed to stutter once (risk #5).
//! - Device loss (risk #5): any VK_ERROR_DEVICE_LOST (fence wait, acquire,
//!   submit, present) triggers a full device-scoped destroy + re-init
//!   (instance and surface survive; everything else is recreated) and
//!   `draw` returns error.DeviceLost so the caller drops the frame.
//!
//! FrameStats honesty (perf contract rule 6): `acquire_wait_ns` covers
//! fence-wait + swapchain acquire — the true CPU throttle point.
//! `submit_ns` covers command recording + vkQueueSubmit — the CPU-side cost
//! of getting the frame on its way to the GPU. Nothing is estimated here;
//! the input→photon estimation lives in the latency overlay.
//!
//! ---------------------------------------------------------------------------
//! Memory model (decision #13 shape)
//! ---------------------------------------------------------------------------
//! Hand-rolled bump-pool allocator over vkAllocateMemory (see GpuAllocator):
//! one device-memory allocation per memory-type pool, persistent mapping for
//! host-visible pools. Per-frame vertex/index data lives in persistently
//! mapped host-visible buffers — one pair per frame in flight, `@memcpy`-ed
//! in per draw, zero per-frame allocation. The atlas uploads once through a
//! staging buffer into a device-local image. v1 has no per-buffer free
//! (pools reclaim at deinit); the device-local ring for vertex data lands
//! with the perf pass.
//!
//! Color space note: the surface format is picked non-SRGB on purpose for v1
//! (the shader pipeline treats colors as sRGB-agnostic byte values; HDR and
//! proper transfer functions land in Phase 5).
//!
//! Debug builds (builtin.mode == .Debug) request VK_LAYER_KHRONOS_validation
//! and VK_EXT_debug_utils when available (validation is not installed on this
//! host — a missing layer degrades to a warning, never an error) and name
//! every long-lived object for RenderDoc.

const std = @import("std");
const builtin = @import("builtin");
const batcher = @import("../ui/batcher.zig");

const c = @cImport({
    @cInclude("time.h"); // clock_gettime for FrameStats
    @cInclude("vulkan/vulkan.h");
});
const sdl = @cImport({
    @cInclude("SDL3/SDL.h");
    @cInclude("SDL3/SDL_vulkan.h");
});

/// VK_MAKE_API_VERSION(0, 1, 3, 0) — function-like macros do not translate.
const vk_api_version_1_3: u32 = (1 << 22) | (3 << 12);

const debug_build = builtin.mode == .Debug;

const validation_layer = "VK_LAYER_KHRONOS_validation";
const debug_utils_ext = "VK_EXT_debug_utils";
const swapchain_ext = "VK_KHR_swapchain";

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

/// Monotonic nanoseconds via libc (CLOCK_MONOTONIC == 1 on the Linux/glibc
/// ABI; the enum constant does not survive translate-c, the ABI value does).
fn nowNs() u64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(1, &ts);
    return @as(u64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(ts.tv_nsec));
}

// ---------------------------------------------------------------------------
// Pure helpers (no Vulkan state — unit-tested below and reusable by the
// headless test suite).
// ---------------------------------------------------------------------------

/// Surface-format pick: prefer B8G8R8A8/R8G8B8A8 UNORM with the default
/// (non-SRGB, see module docs) color space; any matching UNORM format next;
/// otherwise the driver's first entry. Returns null for an empty list.
pub fn pickSurfaceFormat(formats: []const c.VkSurfaceFormatKHR) ?c.VkSurfaceFormatKHR {
    if (formats.len == 0) return null;
    const bgra_unorm: c.VkFormat = u(c.VK_FORMAT_B8G8R8A8_UNORM);
    const rgba_unorm: c.VkFormat = u(c.VK_FORMAT_R8G8B8A8_UNORM);
    const srgb_nonlinear: c.VkColorSpaceKHR = u(c.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR);
    for (formats) |f| if (f.format == bgra_unorm and f.colorSpace == srgb_nonlinear) return f;
    for (formats) |f| if (f.format == rgba_unorm and f.colorSpace == srgb_nonlinear) return f;
    for (formats) |f| if (f.format == bgra_unorm) return f;
    for (formats) |f| if (f.format == rgba_unorm) return f;
    return formats[0];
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

/// Pixel→NDC push constant for quad.vert, including the y-down flip:
/// u_screen = (2/w, -2/h, -1, 1) so gl_Position = pos * xy + zw maps
/// (0,0) → (-1,+1) top-left and (w,h) → (+1,-1) bottom-right.
pub fn screenPushConstant(width: u32, height: u32) [4]f32 {
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    return .{ 2.0 / w, -2.0 / h, -1.0, 1.0 };
}

/// The exact vertex-shader transform, as a pure function (kept in lockstep
/// with shaders/quad.vert and screenPushConstant).
pub fn pixelToNdc(px: f32, py: f32, width: u32, height: u32) [2]f32 {
    const pc = screenPushConstant(width, height);
    return .{ px * pc[0] + pc[2], py * pc[1] + pc[3] };
}

/// Batch scissor rect (pixel space, y-down) → VkRect2D, clamped to the
/// swapchain extent (y-down pixel coords pass through unchanged — the y-flip
/// happens in the vertex shader, so framebuffer and editor rows coincide).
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
    };

    fn deinit(self: *GpuAllocator) void {
        if (self.device != null) {
            for (self.pools.items) |p| c.vkFreeMemory(self.device, p.memory, null);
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
        const alloc_info = c.VkMemoryAllocateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO),
            .allocationSize = pool_size,
            .memoryTypeIndex = type_index,
        };
        var memory: c.VkDeviceMemory = null;
        try check(c.vkAllocateMemory(self.device, &alloc_info, null, &memory));
        errdefer c.vkFreeMemory(self.device, memory, null);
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
            try check(c.vkMapMemory(self.device, memory, 0, c.VK_WHOLE_SIZE, 0, &ptr));
            p.mapped = @ptrCast(ptr.?);
        }
        p.used = size; // offset 0, aligned by construction
        return .{ .pool_idx = self.pools.items.len - 1, .offset = 0 };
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
            .sharingMode = u(c.VK_SHARING_MODE_EXCLUSIVE),
        };
        var buffer: c.VkBuffer = null;
        try check(c.vkCreateBuffer(self.device, &create_info, null, &buffer));
        errdefer c.vkDestroyBuffer(self.device, buffer, null);
        var reqs: c.VkMemoryRequirements = undefined;
        c.vkGetBufferMemoryRequirements(self.device, buffer, &reqs);
        const type_index = self.memoryTypeIndex(reqs.memoryTypeBits, required_props) orelse
            return error.NoVulkanMemoryType;
        const s = try self.slot(type_index, reqs.size, @max(reqs.alignment, alloc_align));
        const pool = &self.pools.items[s.pool_idx];
        try check(c.vkBindBufferMemory(self.device, buffer, pool.memory, s.offset));
        return .{
            .buffer = buffer,
            .offset = s.offset,
            .pool_idx = s.pool_idx,
            .size = reqs.size,
            .mapped = pool.mapped,
        };
    }

    fn allocImageMemory(
        self: *GpuAllocator,
        image: c.VkImage,
        required_props: c.VkMemoryPropertyFlags,
    ) !void {
        var reqs: c.VkMemoryRequirements = undefined;
        c.vkGetImageMemoryRequirements(self.device, image, &reqs);
        const type_index = self.memoryTypeIndex(reqs.memoryTypeBits, required_props) orelse
            return error.NoVulkanMemoryType;
        const s = try self.slot(type_index, reqs.size, @max(reqs.alignment, alloc_align));
        try check(c.vkBindImageMemory(
            self.device,
            image,
            self.pools.items[s.pool_idx].memory,
            s.offset,
        ));
    }
};

// ---------------------------------------------------------------------------
// Renderer
// ---------------------------------------------------------------------------

/// Opaque handle to an uploaded R8 coverage texture.
pub const Texture = struct { id: u32 };

/// Latency-overlay feed — honest measurements for the current frame.
pub const FrameStats = struct {
    /// Fence wait + swapchain acquire: the CPU throttle point.
    acquire_wait_ns: u64,
    /// Command recording + queue submit (CPU-side frame cost).
    submit_ns: u64,
};

const frames_in_flight = 2;
const max_textures = 64;

/// Per-frame-in-flight capacity of the persistent-mapped batch buffers
/// (~209k vertices / ~1M u16 indices). Batches exceeding this are rejected
/// with error.BatchTooLarge — the batcher's u16 index cap keeps real frames
/// far below.
const frame_vertex_bytes: u64 = 4 << 20;
const frame_index_bytes: u64 = 2 << 20;

const TextureRes = struct {
    image: c.VkImage,
    view: c.VkImageView,
    set: c.VkDescriptorSet,
    width: u32,
    height: u32,
};

const Frame = struct {
    command_buffer: c.VkCommandBuffer = null,
    /// Signals "swapchain image acquired" for this frame slot.
    image_available: c.VkSemaphore = null,
    /// Signals "frame is rendered"; present waits on it.
    render_finished: c.VkSemaphore = null,
    /// Per-frame fence: throttles CPU reuse of this slot (see sync model).
    fence: c.VkFence = null,
    /// Persistent-mapped host-visible batch buffers (this frame slot only).
    /// Optional so a partially-initialized frame deinitializes safely.
    vertices: ?GpuAllocator.BufferAlloc = null,
    indices: ?GpuAllocator.BufferAlloc = null,
};

/// Everything device-scoped: destroyed and rebuilt wholesale on device loss.
const Dev = struct {
    device: c.VkDevice = null,
    graphics_family: u32 = 0,
    present_family: u32 = 0,
    graphics_queue: c.VkQueue = null,
    present_queue: c.VkQueue = null,
    allocator: GpuAllocator = undefined,
    cmd_pool: c.VkCommandPool = null,
    sampler: c.VkSampler = null,
    desc_layout: c.VkDescriptorSetLayout = null,
    desc_pool: c.VkDescriptorPool = null,
    pipe_layout: c.VkPipelineLayout = null,
    pipe_solid: c.VkPipeline = null,
    pipe_text: c.VkPipeline = null,
    swapchain: c.VkSwapchainKHR = null,
    format: c.VkFormat = 0,
    present_mode: c.VkPresentModeKHR = 0,
    extent: c.VkExtent2D = .{},
    images: []c.VkImage = &.{},
    views: []c.VkImageView = &.{},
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

    dev: Dev = .{},

    /// Next frame slot to use (round-robin over frames_in_flight).
    frame_index: u32 = 0,
    /// Set when present reported OUT_OF_DATE/SUBOPTIMAL; rebuilt next draw.
    swapchain_dirty: bool = false,

    last_acquire_wait_ns: u64 = 0,
    last_submit_ns: u64 = 0,

    /// Uploaded textures. NOTE: a device-loss recovery clears this list —
    /// Texture ids are only valid until then; re-upload after recovery.
    textures: std.ArrayList(TextureRes) = .empty,

    // Embedded SPIR-V (the orchestrator compiles shaders/*.glsl with
    // glslangValidator into these paths before any build).
    const quad_vert_spv align(4) = @embedFile("shaders/quad.vert.spv").*;
    const quad_solid_frag_spv align(4) = @embedFile("shaders/quad_solid.frag.spv").*;
    const quad_text_frag_spv align(4) = @embedFile("shaders/quad_text.frag.spv").*;

    // ------------------------------------------------------------------ //

    pub fn init(allocator: std.mem.Allocator, sdl_window: *anyopaque) !Renderer {
        var r: Renderer = .{ .gpa = allocator, .sdl_window = sdl_window };
        errdefer r.deinit();

        // -- instance -------------------------------------------------
        var ext_count: u32 = 0;
        const sdl_exts = sdl.SDL_Vulkan_GetInstanceExtensions(&ext_count) orelse
            return error.InstanceExtensionsUnavailable;
        // SDL's list + VK_EXT_debug_utils in debug builds (naming/messenger).
        var ext_names: [16][*:0]const u8 = undefined;
        if (ext_count + @intFromBool(debug_build) > ext_names.len)
            return error.TooManyInstanceExtensions;
        for (0..ext_count) |i| ext_names[i] = @ptrCast(sdl_exts[i]);
        if (debug_build) ext_names[ext_count] = debug_utils_ext;
        const enabled_ext_count: u32 = ext_count + @intFromBool(debug_build);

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
        try check(c.vkCreateInstance(&instance_info, null, &r.instance));

        r.dbg_create = @ptrCast(c.vkGetInstanceProcAddr(r.instance, "vkCreateDebugUtilsMessengerEXT"));
        r.dbg_destroy = @ptrCast(c.vkGetInstanceProcAddr(r.instance, "vkDestroyDebugUtilsMessengerEXT"));
        r.dbg_set_name = @ptrCast(c.vkGetInstanceProcAddr(r.instance, "vkSetDebugUtilsObjectNameEXT"));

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
        self.textures.deinit(self.gpa);
        if (self.instance != null) {
            if (self.surface != null)
                c.vkDestroySurfaceKHR(self.instance, self.surface, null);
            if (self.debug_messenger != null)
                if (self.dbg_destroy) |f| f(self.instance, self.debug_messenger, null);
            c.vkDestroyInstance(self.instance, null);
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
        };
    }

    /// Explicit swapchain rebuild (resize notifications that bypass draw's
    /// internal handling). Safe to call any time the device is alive.
    pub fn recreate(self: *Renderer) !void {
        self.swapchain_dirty = false;
        _ = c.vkDeviceWaitIdle(self.dev.device);
        try self.createSwapchain();
    }

    /// Uploads an R8 coverage texture (device-local, one staging copy).
    /// `pixels` must be exactly width*height bytes (1 byte/texel).
    pub fn uploadTexture(
        self: *Renderer,
        pixels: []const u8,
        width: u32,
        height: u32,
    ) !Texture {
        if (pixels.len != @as(usize, width) * @as(usize, height))
            return error.TextureSizeMismatch;
        if (self.textures.items.len >= max_textures)
            return error.DescriptorPoolExhausted;
        const dev = &self.dev;

        const image_ci = c.VkImageCreateInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO),
            .flags = 0,
            .imageType = u(c.VK_IMAGE_TYPE_2D),
            .format = u(c.VK_FORMAT_R8_UNORM),
            .extent = .{ .width = width, .height = height, .depth = 1 },
            .mipLevels = 1,
            .arrayLayers = 1,
            .samples = u(c.VK_SAMPLE_COUNT_1_BIT),
            .tiling = u(c.VK_IMAGE_TILING_OPTIMAL),
            .usage = u(c.VK_IMAGE_USAGE_TRANSFER_DST_BIT | c.VK_IMAGE_USAGE_SAMPLED_BIT),
            .sharingMode = u(c.VK_SHARING_MODE_EXCLUSIVE),
            .initialLayout = u(c.VK_IMAGE_LAYOUT_UNDEFINED),
        };
        var image: c.VkImage = null;
        try check(c.vkCreateImage(dev.device, &image_ci, null, &image));
        errdefer c.vkDestroyImage(dev.device, image, null);
        // Device-local (optimal tiling); staging copy fills it.
        try dev.allocator.allocImageMemory(image, @intCast(c.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT));
        setName(dev.device, c.VK_OBJECT_TYPE_IMAGE, image, "nitro atlas page", self.dbg_set_name);

        const staging = try dev.allocator.allocBuffer(
            pixels.len,
            u(c.VK_BUFFER_USAGE_TRANSFER_SRC_BIT),
            @intCast(c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT),
        );
        defer c.vkDestroyBuffer(dev.device, staging.buffer, null);
        const staging_base = staging.mapped orelse return error.StagingNotMapped;
        const dst = staging_base + @as(usize, @intCast(staging.offset));
        @memcpy(dst[0..pixels.len], pixels);

        // One-shot command buffer: UNDEFINED → TRANSFER_DST → copy →
        // SHADER_READ_ONLY. Own fence; the graphics queue serializes it
        // against frame submits.
        var cmd: c.VkCommandBuffer = null;
        try check(c.vkAllocateCommandBuffers(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO),
            .commandPool = dev.cmd_pool,
            .level = u(c.VK_COMMAND_BUFFER_LEVEL_PRIMARY),
            .commandBufferCount = 1,
        }, &cmd));
        defer c.vkFreeCommandBuffers(dev.device, dev.cmd_pool, 1, one(c.VkCommandBuffer, cmd));

        try check(c.vkBeginCommandBuffer(cmd, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO),
            .flags = u(c.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT),
        }));
        imgBarrier(
            cmd,
            image,
            u(c.VK_IMAGE_LAYOUT_UNDEFINED),
            u(c.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL),
            u(c.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT),
            0,
            u(c.VK_PIPELINE_STAGE_TRANSFER_BIT),
            u(c.VK_ACCESS_TRANSFER_WRITE_BIT),
        );
        c.vkCmdCopyBufferToImage(cmd, staging.buffer, image, u(c.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL), 1, one(c.VkBufferImageCopy, .{
            .bufferOffset = 0,
            .bufferRowLength = 0, // tightly packed
            .bufferImageHeight = 0,
            .imageSubresource = .{
                .aspectMask = u(c.VK_IMAGE_ASPECT_COLOR_BIT),
                .mipLevel = 0,
                .baseArrayLayer = 0,
                .layerCount = 1,
            },
            .imageOffset = .{},
            .imageExtent = .{ .width = width, .height = height, .depth = 1 },
        }));
        imgBarrier(
            cmd,
            image,
            u(c.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL),
            u(c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL),
            u(c.VK_PIPELINE_STAGE_TRANSFER_BIT),
            u(c.VK_ACCESS_TRANSFER_WRITE_BIT),
            u(c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT),
            u(c.VK_ACCESS_SHADER_READ_BIT),
        );
        try check(c.vkEndCommandBuffer(cmd));

        var upload_fence: c.VkFence = null;
        try check(c.vkCreateFence(dev.device, &.{ .sType = u(c.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO) }, null, &upload_fence));
        defer c.vkDestroyFence(dev.device, upload_fence, null);
        try check(c.vkQueueSubmit(dev.graphics_queue, 1, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_SUBMIT_INFO),
            .commandBufferCount = 1,
            .pCommandBuffers = one(c.VkCommandBuffer, cmd),
        }, upload_fence));
        try check(c.vkWaitForFences(dev.device, 1, &upload_fence, c.VK_TRUE, ~@as(u64, 0)));

        // View + descriptor set for the text pipeline (binding 0).
        var view: c.VkImageView = null;
        try check(c.vkCreateImageView(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO),
            .image = image,
            .viewType = u(c.VK_IMAGE_VIEW_TYPE_2D),
            .format = u(c.VK_FORMAT_R8_UNORM),
            .subresourceRange = .{
                .aspectMask = u(c.VK_IMAGE_ASPECT_COLOR_BIT),
                .baseMipLevel = 0,
                .levelCount = 1,
                .baseArrayLayer = 0,
                .layerCount = 1,
            },
        }, null, &view));
        errdefer c.vkDestroyImageView(dev.device, view, null);

        var set: c.VkDescriptorSet = null;
        try check(c.vkAllocateDescriptorSets(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO),
            .descriptorPool = dev.desc_pool,
            .descriptorSetCount = 1,
            .pSetLayouts = one(c.VkDescriptorSetLayout, dev.desc_layout),
        }, &set));
        const image_info = c.VkDescriptorImageInfo{
            .sampler = dev.sampler,
            .imageView = view,
            .imageLayout = u(c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL),
        };
        c.vkUpdateDescriptorSets(dev.device, 1, one(c.VkWriteDescriptorSet, .{
            .sType = u(c.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET),
            .dstSet = set,
            .dstBinding = 0,
            .descriptorCount = 1,
            .descriptorType = u(c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER),
            .pImageInfo = &image_info,
        }), 0, null);

        try self.textures.append(self.gpa, .{
            .image = image,
            .view = view,
            .set = set,
            .width = width,
            .height = height,
        });
        return .{ .id = @intCast(self.textures.items.len - 1) };
    }

    /// One full frame: acquire → write batch into this frame's mapped
    /// buffers → record (clear + per-DrawOp pipeline/scissor/push-constant/
    /// drawIndexed) → submit → present. OUT_OF_DATE/SUBOPTIMAL are handled
    /// by internal swapchain rebuild; VK_ERROR_DEVICE_LOST triggers the full
    /// recreate path and is returned as error.DeviceLost (frame dropped).
    pub fn draw(
        self: *Renderer,
        batch: batcher.Batch,
        atlas: Texture,
        clear: [4]f32,
    ) !void {
        if (self.swapchain_dirty) {
            self.swapchain_dirty = false;
            self.recreateSwapchain() catch |e| return self.mapDeviceLost(e);
        }
        const dev = &self.dev;
        const frame = &dev.frames[self.frame_index];

        // ---- acquire section: the honest CPU throttle point ------------
        const acquire_start = nowNs();
        self.waitFrame(frame) catch |e| return self.mapDeviceLost(e);
        var image_index: u32 = 0;
        var acq = c.vkAcquireNextImageKHR(
            dev.device,
            dev.swapchain,
            ~@as(u64, 0),
            frame.image_available,
            null,
            &image_index,
        );
        if (acq == c.VK_ERROR_OUT_OF_DATE_KHR) {
            self.recreateSwapchain() catch |e| return self.mapDeviceLost(e);
            acq = c.vkAcquireNextImageKHR(
                dev.device,
                dev.swapchain,
                ~@as(u64, 0),
                frame.image_available,
                null,
                &image_index,
            );
        }
        if (acq < 0) return self.mapDeviceLost(mapResult(acq));
        self.last_acquire_wait_ns = nowNs() - acquire_start;

        // ---- batch upload into this frame's persistent-mapped buffers ---
        try self.copyBatch(frame, batch);

        // ---- record + submit -------------------------------------------
        const submit_start = nowNs();
        self.recordAndSubmit(frame, batch, atlas, clear, image_index) catch |e|
            return self.mapDeviceLost(e);
        self.last_submit_ns = nowNs() - submit_start;

        // ---- present ----------------------------------------------------
        const pres = c.vkQueuePresentKHR(dev.present_queue, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_PRESENT_INFO_KHR),
            .waitSemaphoreCount = 1,
            .pWaitSemaphores = one(c.VkSemaphore, frame.render_finished),
            .swapchainCount = 1,
            .pSwapchains = one(c.VkSwapchainKHR, dev.swapchain),
            .pImageIndices = one(u32, image_index),
        });
        if (pres == c.VK_ERROR_OUT_OF_DATE_KHR or pres == c.VK_SUBOPTIMAL_KHR) {
            self.swapchain_dirty = true;
        } else if (pres < 0) {
            return self.mapDeviceLost(mapResult(pres));
        }

        self.frame_index = (self.frame_index + 1) % frames_in_flight;
    }

    // ------------------------------------------------------------------ //
    // Internals
    // ------------------------------------------------------------------ //

    fn waitFrame(self: *Renderer, frame: *Frame) !void {
        try check(c.vkWaitForFences(
            self.dev.device,
            1,
            &frame.fence,
            c.VK_TRUE,
            ~@as(u64, 0),
        ));
        try check(c.vkResetFences(self.dev.device, 1, &frame.fence));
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
    }

    fn recordAndSubmit(
        self: *Renderer,
        frame: *Frame,
        batch: batcher.Batch,
        atlas: Texture,
        clear: [4]f32,
        image_index: u32,
    ) !void {
        const dev = &self.dev;
        const cmd = frame.command_buffer;

        try check(c.vkResetCommandBuffer(cmd, 0));
        try check(c.vkBeginCommandBuffer(cmd, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO),
            .flags = u(c.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT),
        }));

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
        );

        const attachment = c.VkRenderingAttachmentInfo{
            .sType = u(c.VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO),
            .imageView = dev.views[image_index],
            .imageLayout = u(c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL),
            .loadOp = u(c.VK_ATTACHMENT_LOAD_OP_CLEAR),
            .storeOp = u(c.VK_ATTACHMENT_STORE_OP_STORE),
            .clearValue = .{ .color = .{ .float32 = clear } },
        };
        // No depth attachment in v1 (decision #4: per-pass toggle when 3D
        // lands — add a pDepthAttachment here, not a new architecture).
        c.vkCmdBeginRendering(cmd, &.{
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
        c.vkCmdSetViewport(cmd, 0, 1, &viewport);

        // Same transform for every op this frame (set once; both pipelines
        // share the layout, so the push constant stays valid across binds).
        const pc = screenPushConstant(dev.extent.width, dev.extent.height);
        c.vkCmdPushConstants(
            cmd,
            dev.pipe_layout,
            u(c.VK_SHADER_STAGE_VERTEX_BIT),
            0,
            @sizeOf([4]f32),
            @ptrCast(&pc),
        );
        const vtx = frame.vertices orelse return error.FrameBuffersMissing;
        const idx = frame.indices orelse return error.FrameBuffersMissing;
        c.vkCmdBindVertexBuffers(cmd, 0, 1, one(c.VkBuffer, vtx.buffer), one(c.VkDeviceSize, 0));
        c.vkCmdBindIndexBuffer(cmd, idx.buffer, 0, u(c.VK_INDEX_TYPE_UINT16));

        if (atlas.id >= self.textures.items.len) return error.UnknownTexture;
        const set = self.textures.items[atlas.id].set;
        c.vkCmdBindDescriptorSets(cmd, u(c.VK_PIPELINE_BIND_POINT_GRAPHICS), dev.pipe_layout, 0, 1, one(c.VkDescriptorSet, set), 0, null);

        for (batch.ops) |op| {
            c.vkCmdBindPipeline(cmd, u(c.VK_PIPELINE_BIND_POINT_GRAPHICS), switch (op.pipeline) {
                .solid => dev.pipe_solid,
                .text => dev.pipe_text,
            });
            const scissor = [_]c.VkRect2D{scissorRect(op.scissor, dev.extent)};
            c.vkCmdSetScissor(cmd, 0, 1, &scissor);
            c.vkCmdDrawIndexed(cmd, op.index_count, 1, op.first_index, 0, 0);
        }

        c.vkCmdEndRendering(cmd);

        // COLOR_ATTACHMENT_OPTIMAL → PRESENT_SRC_KHR for the next acquire.
        imgBarrier(
            cmd,
            dev.images[image_index],
            u(c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL),
            u(c.VK_IMAGE_LAYOUT_PRESENT_SRC_KHR),
            u(c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT),
            u(c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT),
            u(c.VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT),
            u(c.VK_ACCESS_MEMORY_READ_BIT),
        );
        try check(c.vkEndCommandBuffer(cmd));

        const wait_stage = [_]c.VkPipelineStageFlags{
            u(c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT),
        };
        try check(c.vkQueueSubmit(dev.graphics_queue, 1, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_SUBMIT_INFO),
            .waitSemaphoreCount = 1,
            .pWaitSemaphores = one(c.VkSemaphore, frame.image_available),
            .pWaitDstStageMask = &wait_stage,
            .commandBufferCount = 1,
            .pCommandBuffers = one(c.VkCommandBuffer, cmd),
            .signalSemaphoreCount = 1,
            .pSignalSemaphores = one(c.VkSemaphore, frame.render_finished),
        }, frame.fence));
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

    fn instanceLayerAvailable(name: []const u8) bool {
        var count: u32 = 0;
        if (c.vkEnumerateInstanceLayerProperties(&count, null) != c.VK_SUCCESS) return false;
        var buf: [32]c.VkLayerProperties = undefined;
        if (count > buf.len) count = buf.len;
        if (c.vkEnumerateInstanceLayerProperties(&count, &buf) != c.VK_SUCCESS) return false;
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
    };

    /// Discrete-over-integrated pick among devices that support the
    /// swapchain extension and can present on some queue family. First
    /// highest score wins (deterministic).
    fn chooseDevice(self: *Renderer) !DeviceChoice {
        var count: u32 = 0;
        try check(c.vkEnumeratePhysicalDevices(self.instance, &count, null));
        if (count == 0) return error.NoVulkanDevice;
        var pds: [16]c.VkPhysicalDevice = undefined;
        if (count > pds.len) count = pds.len;
        try check(c.vkEnumeratePhysicalDevices(self.instance, &count, &pds));

        var best: ?DeviceChoice = null;
        var best_score: i32 = -1;
        for (pds[0..count], 0..) |pd, i| {
            if (!deviceHasSwapchainExt(pd)) {
                std.debug.print("nitro/vulkan: device {} rejected: no swapchain ext\n", .{i});
                continue;
            }
            const fams = findQueueFamilies(pd, self.surface) orelse {
                std.debug.print("nitro/vulkan: device {} rejected: no queue families\n", .{i});
                continue;
            };
            std.debug.print("nitro/vulkan: device {} accepted\n", .{i});
            var props: c.VkPhysicalDeviceProperties = undefined;
            c.vkGetPhysicalDeviceProperties(pd, &props);
            const discrete: c.VkPhysicalDeviceType = u(c.VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU);
            const integrated: c.VkPhysicalDeviceType = u(c.VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU);
            const score: i32 = switch (props.deviceType) {
                discrete => 2,
                integrated => 1,
                else => 0,
            };
            if (score > best_score) {
                best_score = score;
                best = .{ .pd = pd, .graphics_family = fams.graphics, .present_family = fams.present };
            }
        }
        return best orelse error.NoVulkanDevice;
    }

    fn deviceHasSwapchainExt(pd: c.VkPhysicalDevice) bool {
        var count: u32 = 0;
        if (c.vkEnumerateDeviceExtensionProperties(pd, null, &count, null) != c.VK_SUCCESS) return false;
        var buf: [128]c.VkExtensionProperties = undefined;
        var n: u32 = @min(count, buf.len);
        const status = c.vkEnumerateDeviceExtensionProperties(pd, null, &n, &buf);
        // VK_INCOMPLETE means the driver has more than `n` entries; the
        // first `n` are still valid. NVIDIA exposes >64 — do not reject.
        if (status != c.VK_SUCCESS and status != c.VK_INCOMPLETE) return false;
        for (buf[0..n]) |ext| {
            if (std.mem.eql(u8, std.mem.sliceTo(&ext.extensionName, 0), swapchain_ext)) return true;
        }
        return false;
    }

    const QueueFamilies = struct { graphics: u32, present: u32 };

    /// Graphics family + a family that can present on `surface`. Prefers a
    /// single family that does both (the common discrete-GPU case); falls
    /// back to first graphics + first present-capable family.
    fn findQueueFamilies(pd: c.VkPhysicalDevice, surface: c.VkSurfaceKHR) ?QueueFamilies {
        var count: u32 = 0;
        c.vkGetPhysicalDeviceQueueFamilyProperties(pd, &count, null);
        if (count == 0) return null;
        var fams: [32]c.VkQueueFamilyProperties = undefined;
        if (count > fams.len) count = fams.len;
        c.vkGetPhysicalDeviceQueueFamilyProperties(pd, &count, &fams);

        const graphics_bit: c.VkQueueFlags = u(c.VK_QUEUE_GRAPHICS_BIT);
        var graphics: ?u32 = null;
        var present: ?u32 = null;
        for (0..count) |i| {
            var supports_present: c.VkBool32 = 0;
            if (c.vkGetPhysicalDeviceSurfaceSupportKHR(pd, @intCast(i), surface, &supports_present) != c.VK_SUCCESS) continue;
            if (graphics == null and (fams[i].queueFlags & graphics_bit) != 0) graphics = @intCast(i);
            if (present == null and supports_present != 0) present = @intCast(i);
            if (graphics != null and present != null) break;
        }
        if (graphics == null) return null;
        // Prefer one family that both renders and presents: one queue, one
        // EXCLUSIVE-owned swapchain, no cross-family handoff.
        {
            var same_family_ok: c.VkBool32 = 0;
            if (c.vkGetPhysicalDeviceSurfaceSupportKHR(pd, graphics.?, surface, &same_family_ok) == c.VK_SUCCESS and same_family_ok != 0) {
                present = graphics;
            }
        }
        if (present == null) {
            for (0..count) |i| {
                var s: c.VkBool32 = 0;
                if (c.vkGetPhysicalDeviceSurfaceSupportKHR(pd, @intCast(i), surface, &s) != c.VK_SUCCESS) continue;
                if (s != 0) {
                    present = @intCast(i);
                    break;
                }
            }
        }
        return .{
            .graphics = graphics.?,
            .present = present orelse return null,
        };
    }

    fn initDevice(self: *Renderer) !void {
        // allocator field first: deinitDevice (error paths) touches it.
        self.dev = .{ .allocator = .{ .gpa = self.gpa } };
        const dev = &self.dev;

        const choice = try self.chooseDevice();
        self.physical_device = choice.pd;
        dev.graphics_family = choice.graphics_family;
        dev.present_family = choice.present_family;

        // -- device + queues ------------------------------------------
        const queue_prio = [_]f32{1.0};
        var queue_infos: [2]c.VkDeviceQueueCreateInfo = undefined;
        var queue_info_count: u32 = 0;
        queue_infos[0] = .{
            .sType = u(c.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO),
            .queueFamilyIndex = dev.graphics_family,
            .queueCount = 1,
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
        const device_exts = [_][*:0]const u8{swapchain_ext};
        try check(c.vkCreateDevice(self.physical_device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO),
            .queueCreateInfoCount = queue_info_count,
            .pQueueCreateInfos = &queue_infos,
            .enabledExtensionCount = 1,
            .ppEnabledExtensionNames = @ptrCast(&device_exts),
            .pEnabledFeatures = null, // core 1.3 dynamic rendering needs no feature bits
        }, null, &dev.device));
        c.vkGetDeviceQueue(dev.device, dev.graphics_family, 0, &dev.graphics_queue);
        c.vkGetDeviceQueue(dev.device, dev.present_family, 0, &dev.present_queue);

        var mem_props: c.VkPhysicalDeviceMemoryProperties = undefined;
        c.vkGetPhysicalDeviceMemoryProperties(self.physical_device, &mem_props);
        dev.allocator.device = dev.device;
        dev.allocator.mem_props = mem_props;

        setName(dev.device, c.VK_OBJECT_TYPE_DEVICE, dev.device, "nitro device", self.dbg_set_name);
        setName(dev.device, c.VK_OBJECT_TYPE_QUEUE, dev.graphics_queue, "nitro graphics queue", self.dbg_set_name);

        // -- command pool ---------------------------------------------
        try check(c.vkCreateCommandPool(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO),
            .flags = u(c.VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT),
            .queueFamilyIndex = dev.graphics_family,
        }, null, &dev.cmd_pool));

        // -- sampler + descriptor machinery for the text pipeline ------
        try check(c.vkCreateSampler(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO),
            .magFilter = u(c.VK_FILTER_LINEAR),
            .minFilter = u(c.VK_FILTER_LINEAR),
            .mipmapMode = u(c.VK_SAMPLER_MIPMAP_MODE_NEAREST),
            .addressModeU = u(c.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE),
            .addressModeV = u(c.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE),
            .addressModeW = u(c.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE),
            .anisotropyEnable = c.VK_FALSE,
            .minLod = 0,
            .maxLod = 0,
            .borderColor = u(c.VK_BORDER_COLOR_INT_OPAQUE_BLACK),
            .unnormalizedCoordinates = c.VK_FALSE,
        }, null, &dev.sampler));
        setName(dev.device, c.VK_OBJECT_TYPE_SAMPLER, dev.sampler, "nitro atlas sampler", self.dbg_set_name);

        try check(c.vkCreateDescriptorSetLayout(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO),
            .bindingCount = 1,
            .pBindings = blk: {
                const bindings = [_]c.VkDescriptorSetLayoutBinding{.{
                    .binding = 0,
                    .descriptorCount = 1,
                    .descriptorType = u(c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER),
                    .stageFlags = u(c.VK_SHADER_STAGE_FRAGMENT_BIT),
                }};
                break :blk &bindings;
            },
        }, null, &dev.desc_layout));
        try check(c.vkCreateDescriptorPool(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO),
            .maxSets = max_textures,
            .poolSizeCount = 1,
            .pPoolSizes = blk: {
                const pool_sizes = [_]c.VkDescriptorPoolSize{.{
                    .type = u(c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER),
                    .descriptorCount = max_textures,
                }};
                break :blk &pool_sizes;
            },
        }, null, &dev.desc_pool));

        // One shared pipeline layout (set 0 declared for both pipelines;
        // the solid pipeline simply never samples it — this keeps push
        // constants/layout compatibility uniform across pipeline binds).
        try check(c.vkCreatePipelineLayout(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO),
            .setLayoutCount = 1,
            .pSetLayouts = one(c.VkDescriptorSetLayout, dev.desc_layout),
            .pushConstantRangeCount = 1,
            .pPushConstantRanges = blk: {
                const push_ranges = [_]c.VkPushConstantRange{.{
                    .stageFlags = u(c.VK_SHADER_STAGE_VERTEX_BIT),
                    .offset = 0,
                    .size = @sizeOf([4]f32),
                }};
                break :blk &push_ranges;
            },
        }, null, &dev.pipe_layout));

        // -- pipelines (embedded SPIR-V; shared quad.vert) --------------
        const vert_mod = try createShaderModule(dev.device, &quad_vert_spv);
        defer c.vkDestroyShaderModule(dev.device, vert_mod, null);
        const solid_mod = try createShaderModule(dev.device, &quad_solid_frag_spv);
        defer c.vkDestroyShaderModule(dev.device, solid_mod, null);
        const text_mod = try createShaderModule(dev.device, &quad_text_frag_spv);
        defer c.vkDestroyShaderModule(dev.device, text_mod, null);
        dev.pipe_solid = try self.createQuadPipeline(vert_mod, solid_mod);
        dev.pipe_text = try self.createQuadPipeline(vert_mod, text_mod);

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
            try check(c.vkAllocateCommandBuffers(dev.device, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO),
                .commandPool = dev.cmd_pool,
                .level = u(c.VK_COMMAND_BUFFER_LEVEL_PRIMARY),
                .commandBufferCount = 1,
            }, &frame.command_buffer));
            try check(c.vkCreateSemaphore(dev.device, &.{ .sType = u(c.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO) }, null, &frame.image_available));
            try check(c.vkCreateSemaphore(dev.device, &.{ .sType = u(c.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO) }, null, &frame.render_finished));
            try check(c.vkCreateFence(dev.device, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO),
                .flags = u(c.VK_FENCE_CREATE_SIGNALED_BIT),
            }, null, &frame.fence));
            setName(dev.device, c.VK_OBJECT_TYPE_COMMAND_BUFFER, frame.command_buffer, "nitro frame cmd", self.dbg_set_name);
        }

        // -- swapchain ----------------------------------------------------
        try self.createSwapchain();
    }

    fn deinitDevice(self: *Renderer) void {
        const dev = &self.dev;
        if (dev.device == null) return;
        _ = c.vkDeviceWaitIdle(dev.device); // best effort — device loss skips this via caller

        self.destroySwapchainObjects();

        // Textures die with the device (ids become invalid — see docs).
        for (self.textures.items) |t| {
            c.vkDestroyImageView(dev.device, t.view, null);
            c.vkDestroyImage(dev.device, t.image, null);
        }
        self.textures.clearRetainingCapacity();

        if (dev.pipe_solid != null) c.vkDestroyPipeline(dev.device, dev.pipe_solid, null);
        if (dev.pipe_text != null) c.vkDestroyPipeline(dev.device, dev.pipe_text, null);
        if (dev.pipe_layout != null) c.vkDestroyPipelineLayout(dev.device, dev.pipe_layout, null);
        if (dev.desc_pool != null) c.vkDestroyDescriptorPool(dev.device, dev.desc_pool, null);
        if (dev.desc_layout != null) c.vkDestroyDescriptorSetLayout(dev.device, dev.desc_layout, null);
        if (dev.sampler != null) c.vkDestroySampler(dev.device, dev.sampler, null);
        if (dev.cmd_pool != null) c.vkDestroyCommandPool(dev.device, dev.cmd_pool, null);

        for (&dev.frames) |*frame| {
            if (frame.vertices) |v| c.vkDestroyBuffer(dev.device, v.buffer, null);
            if (frame.indices) |ix| c.vkDestroyBuffer(dev.device, ix.buffer, null);
            if (frame.image_available != null) c.vkDestroySemaphore(dev.device, frame.image_available, null);
            if (frame.render_finished != null) c.vkDestroySemaphore(dev.device, frame.render_finished, null);
            if (frame.fence != null) c.vkDestroyFence(dev.device, frame.fence, null);
            frame.* = .{};
        }

        dev.allocator.deinit();
        c.vkDestroyDevice(dev.device, null);
        dev.* = .{ .allocator = .{ .gpa = self.gpa } };
        self.physical_device = null;
    }

    fn createQuadPipeline(
        self: *Renderer,
        vert_module: c.VkShaderModule,
        frag_module: c.VkShaderModule,
    ) !c.VkPipeline {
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
            .pColorAttachmentFormats = &dev.format,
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
        try check(c.vkCreateGraphicsPipelines(dev.device, null, 1, &pipeline_infos, null, &pipeline));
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
        self.destroySwapchainObjects();

        var caps: c.VkSurfaceCapabilitiesKHR = undefined;
        try check(c.vkGetPhysicalDeviceSurfaceCapabilitiesKHR(self.physical_device, self.surface, &caps));
        if ((caps.supportedUsageFlags & @as(c.VkImageUsageFlags, @intCast(c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT))) == 0)
            return error.SwapchainUsageUnsupported;
        if ((caps.supportedCompositeAlpha & @as(c.VkCompositeAlphaFlagsKHR, @intCast(c.VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR))) == 0)
            return error.SwapchainCompositeAlphaUnsupported;

        var format_count: u32 = 0;
        try check(c.vkGetPhysicalDeviceSurfaceFormatsKHR(self.physical_device, self.surface, &format_count, null));
        var formats: [64]c.VkSurfaceFormatKHR = undefined;
        if (format_count > formats.len) format_count = formats.len;
        try check(c.vkGetPhysicalDeviceSurfaceFormatsKHR(self.physical_device, self.surface, &format_count, &formats));
        dev.format = (pickSurfaceFormat(formats[0..format_count]) orelse
            return error.SurfaceFormatUnsupported).format;

        var mode_count: u32 = 0;
        try check(c.vkGetPhysicalDeviceSurfacePresentModesKHR(self.physical_device, self.surface, &mode_count, null));
        var modes: [16]c.VkPresentModeKHR = undefined;
        if (mode_count > modes.len) mode_count = modes.len;
        try check(c.vkGetPhysicalDeviceSurfacePresentModesKHR(self.physical_device, self.surface, &mode_count, &modes));
        dev.present_mode = pickPresentMode(modes[0..mode_count]) orelse
            return error.SurfacePresentModeUnsupported;

        dev.extent = pickSwapExtent(caps, self.windowPixelExtent());

        var image_count: u32 = @max(3, caps.minImageCount);
        if (caps.maxImageCount != 0 and image_count > caps.maxImageCount)
            image_count = caps.maxImageCount;

        // Cross-queue-family swapchain images need CONCURRENT sharing when
        // graphics and present live in different families.
        const family_indices = [_]u32{ dev.graphics_family, dev.present_family };
        const concurrent = dev.graphics_family != dev.present_family;

        try check(c.vkCreateSwapchainKHR(dev.device, &.{
            .sType = u(c.VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR),
            .surface = self.surface,
            .minImageCount = image_count,
            .imageFormat = dev.format,
            .imageColorSpace = u(c.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR),
            .imageExtent = dev.extent,
            .imageArrayLayers = 1,
            .imageUsage = u(c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT),
            .imageSharingMode = if (concurrent) u(c.VK_SHARING_MODE_CONCURRENT) else u(c.VK_SHARING_MODE_EXCLUSIVE),
            .queueFamilyIndexCount = if (concurrent) 2 else 0,
            .pQueueFamilyIndices = if (concurrent) @as([*c]const u32, &family_indices) else null,
            .preTransform = caps.currentTransform,
            .compositeAlpha = u(c.VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR),
            .presentMode = dev.present_mode,
            .clipped = c.VK_TRUE,
            .oldSwapchain = null, // destroy-and-recreate: one resize stutter, risk #5 budget
        }, null, &dev.swapchain));
        setName(dev.device, c.VK_OBJECT_TYPE_SWAPCHAIN_KHR, dev.swapchain, "nitro swapchain", self.dbg_set_name);

        var got: u32 = 0;
        try check(c.vkGetSwapchainImagesKHR(dev.device, dev.swapchain, &got, null));
        const images = try self.gpa.alloc(c.VkImage, got);
        errdefer self.gpa.free(images);
        const views = try self.gpa.alloc(c.VkImageView, got);
        errdefer self.gpa.free(views);
        try check(c.vkGetSwapchainImagesKHR(dev.device, dev.swapchain, &got, images.ptr));

        var created: usize = 0;
        errdefer for (views[0..created]) |v| c.vkDestroyImageView(dev.device, v, null);
        for (images[0..got], 0..) |img, i| {
            try check(c.vkCreateImageView(dev.device, &.{
                .sType = u(c.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO),
                .image = img,
                .viewType = u(c.VK_IMAGE_VIEW_TYPE_2D),
                .format = dev.format,
                .subresourceRange = .{
                    .aspectMask = u(c.VK_IMAGE_ASPECT_COLOR_BIT),
                    .levelCount = 1,
                    .layerCount = 1,
                },
            }, null, &views[i]));
            created += 1;
        }
        dev.images = images;
        dev.views = views;
    }

    fn destroySwapchainObjects(self: *Renderer) void {
        const dev = &self.dev;
        if (dev.device == null) return;
        for (dev.views) |v| c.vkDestroyImageView(dev.device, v, null);
        if (dev.swapchain != null) c.vkDestroySwapchainKHR(dev.device, dev.swapchain, null);
        if (dev.views.len > 0) self.gpa.free(dev.views);
        if (dev.images.len > 0) self.gpa.free(dev.images);
        dev.views = dev.views[0..0];
        dev.images = dev.images[0..0];
        dev.swapchain = null;
    }

    fn recreateSwapchain(self: *Renderer) !void {
        _ = c.vkDeviceWaitIdle(self.dev.device);
        try self.createSwapchain();
    }
};

// ---------------------------------------------------------------------------
// Small free helpers used by Renderer internals
// ---------------------------------------------------------------------------

/// Records a full-image layout transition barrier (queue-family-ignored —
/// graphics and present are the only consumers and both live on our queues).
fn imgBarrier(
    cmd: c.VkCommandBuffer,
    image: c.VkImage,
    old_layout: c.VkImageLayout,
    new_layout: c.VkImageLayout,
    src_stage: c.VkPipelineStageFlags,
    src_access: c.VkAccessFlags,
    dst_stage: c.VkPipelineStageFlags,
    dst_access: c.VkAccessFlags,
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
            .aspectMask = u(c.VK_IMAGE_ASPECT_COLOR_BIT),
            .levelCount = 1,
            .layerCount = 1,
        },
    }};
    c.vkCmdPipelineBarrier(cmd, src_stage, dst_stage, 0, 0, null, 0, null, 1, &image_barriers);
}

fn createShaderModule(device: c.VkDevice, comptime spv: anytype) !c.VkShaderModule {
    // `spv` is one of the align(4) embedded globals; SPIR-V is u32 words.
    const create_info = c.VkShaderModuleCreateInfo{
        .sType = u(c.VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO),
        .codeSize = spv.len,
        .pCode = @ptrCast(@alignCast(spv)),
    };
    var module: c.VkShaderModule = null;
    try check(c.vkCreateShaderModule(device, &create_info, null, &module));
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

test "pickSurfaceFormat preference order" {
    const bgra: c.VkFormat = u(c.VK_FORMAT_B8G8R8A8_UNORM);
    const rgba: c.VkFormat = u(c.VK_FORMAT_R8G8B8A8_UNORM);
    const srgb: c.VkColorSpaceKHR = u(c.VK_COLOR_SPACE_SRGB_NONLINEAR_KHR);
    const other_fmt: c.VkFormat = u(c.VK_FORMAT_A2R10G10B10_UNORM_PACK32);
    const mk = struct {
        fn f(format: c_uint, color: c_uint) c.VkSurfaceFormatKHR {
            return .{ .format = format, .colorSpace = color };
        }
    }.f;

    try testing.expectEqual(@as(?c.VkSurfaceFormatKHR, null), pickSurfaceFormat(&.{}));

    const list = [_]c.VkSurfaceFormatKHR{
        mk(other_fmt, srgb),
        mk(rgba, srgb),
        mk(bgra, u(c.VK_COLOR_SPACE_EXTENDED_SRGB_LINEAR_EXT)),
        mk(bgra, srgb), // preferred
    };
    const picked = pickSurfaceFormat(&list).?;
    try testing.expectEqual(bgra, picked.format);
    try testing.expectEqual(srgb, picked.colorSpace);

    // Without the BGRA/SRGB_NONLINEAR pair, the RGBA/SRGB_NONLINEAR wins.
    const list2 = [_]c.VkSurfaceFormatKHR{
        mk(bgra, u(c.VK_COLOR_SPACE_EXTENDED_SRGB_LINEAR_EXT)),
        mk(rgba, srgb),
    };
    try testing.expectEqual(rgba, pickSurfaceFormat(&list2).?.format);

    // Any-UNORM fallback beats "first entry".
    const list3 = [_]c.VkSurfaceFormatKHR{
        mk(other_fmt, srgb),
        mk(rgba, u(c.VK_COLOR_SPACE_EXTENDED_SRGB_LINEAR_EXT)),
    };
    try testing.expectEqual(rgba, pickSurfaceFormat(&list3).?.format);

    // Last resort: the driver's first entry.
    const list4 = [_]c.VkSurfaceFormatKHR{mk(other_fmt, srgb)};
    try testing.expectEqual(other_fmt, pickSurfaceFormat(&list4).?.format);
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

test "screenPushConstant and pixelToNdc agree, with the y-down flip" {
    const w: u32 = 1280;
    const h: u32 = 800;
    const pc = screenPushConstant(w, h);
    try testing.expectApproxEqAbs(@as(f32, 2.0 / 1280.0), pc[0], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, -2.0 / 800.0), pc[1], 1e-7);
    try testing.expectEqual(@as(f32, -1.0), pc[2]);
    try testing.expectEqual(@as(f32, 1.0), pc[3]);

    // Top-left → NDC (-1, +1); bottom-right → (+1, -1); center → origin.
    const tl = pixelToNdc(0, 0, w, h);
    try testing.expectApproxEqAbs(@as(f32, -1.0), tl[0], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 1.0), tl[1], 1e-7);
    const br = pixelToNdc(1280, 800, w, h);
    try testing.expectApproxEqAbs(@as(f32, 1.0), br[0], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, -1.0), br[1], 1e-7);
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
